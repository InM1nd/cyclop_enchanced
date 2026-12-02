import CyclopLogic
import Darwin
import Foundation

/// Counts the supported CLI processes from a `ps` scan. The npm build of
/// Gemini CLI runs under Node, so it also checks Node's script argument.
/// The Antigravity CLI agent (lowercase `antigravity`, e.g. launched over
/// ACP) runs Gemini too and counts as Gemini; the desktop app's executable
/// is `Antigravity` and is not an agent session.
///
/// Claude.app runs its Claude Code sessions as the same `claude` binary, so
/// those count like any other. ChatGPT.app runs Codex as one `codex
/// app-server` for every thread (plus helpers such as `exec-server`), so a
/// codex process inside an app bundle counts the rollout files it holds
/// open — one per loaded thread — rather than itself. A standalone codex
/// process counts at least once, as before.
@MainActor
final class ProcessMonitorStore: ObservableObject {
    @Published private(set) var claudeCount = 0
    @Published private(set) var codexCount = 0
    @Published private(set) var cursorCount = 0
    @Published private(set) var opencodeCount = 0
    @Published private(set) var geminiCount = 0

    private struct Counts {
        var claude = 0
        var codex = 0
        var cursor = 0
        var opencode = 0
        var gemini = 0

        mutating func add(_ remote: [String: Int]) {
            claude += remote["claude"] ?? 0
            codex += remote["codex"] ?? 0
            cursor += remote["cursor"] ?? 0
            opencode += remote["opencode"] ?? 0
            gemini += remote["gemini"] ?? 0
        }
    }

    /// SSH host aliases whose agents count too (Settings → Usage). Empty: off.
    static let remoteHostsKey = "remoteAgentHosts"
    /// Remote counts by host, with when they were read. SSH runs at most this
    /// often and a silent host is forgotten after `remoteForgetAfter`, so a
    /// slow or offline machine never stalls or blanks the local counts.
    private var remote: [String: (counts: [String: Int], at: Date)] = [:]
    private var remoteInFlight: Set<String> = []
    private static let remoteInterval: TimeInterval = 15
    private static let remoteForgetAfter: TimeInterval = 60

    private var timer: Timer?
    /// Frequent enough that starting a session in another window shows up
    /// while this tab is still open, cheap enough that it costs nothing to
    /// ask five times a minute.
    private static let refreshInterval: TimeInterval = 5

    func setActive(_ active: Bool) {
        guard active else {
            timer?.invalidate()
            timer = nil
            return
        }
        reload()
        timer?.invalidate()
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func reload() {
        Task {
            var counts = await Self.scan()
            let now = Date()
            for (_, entry) in remote where now.timeIntervalSince(entry.at) < Self.remoteForgetAfter {
                counts.add(entry.counts)
            }
            claudeCount = counts.claude
            codexCount = counts.codex
            cursorCount = counts.cursor
            opencodeCount = counts.opencode
            geminiCount = counts.gemini
        }
        refreshRemote()
    }

    private func refreshRemote() {
        let hosts = RemoteAgentScan.hosts(in: UserDefaults.standard.string(forKey: Self.remoteHostsKey) ?? "")
        remote = remote.filter { hosts.contains($0.key) }
        for host in hosts where !remoteInFlight.contains(host) {
            if let last = remote[host]?.at, Date().timeIntervalSince(last) < Self.remoteInterval { continue }
            remoteInFlight.insert(host)
            Task {
                let counts = await Self.scanRemote(host: host)
                remoteInFlight.remove(host)
                guard let counts else { return }
                let changed = remote[host]?.counts != counts
                remote[host] = (counts, Date())
                if changed { reload() }
            }
        }
    }

    /// `ssh host sh -s` with the script on stdin. BatchMode never prompts; a
    /// shared control connection keeps the 15-second polls from paying for a
    /// handshake each time.
    private static nonisolated func scanRemote(host: String) async -> [String: Int]? {
        await Task.detached(priority: .utility) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
            task.arguments = [
                "-o", "BatchMode=yes", "-o", "ConnectTimeout=4",
                "-o", "ControlMaster=auto", "-o", "ControlPath=/tmp/cyclop-ssh-%C", "-o", "ControlPersist=120",
                "--", host, "sh", "-s",
            ]
            let input = Pipe(), output = Pipe()
            task.standardInput = input
            task.standardOutput = output
            task.standardError = FileHandle.nullDevice
            guard (try? task.run()) != nil else { return nil }
            input.fileHandleForWriting.write(Data(RemoteAgentScan.script.utf8))
            try? input.fileHandleForWriting.close()
            let watchdog = DispatchWorkItem { if task.isRunning { task.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            watchdog.cancel()
            guard task.terminationStatus == 0 else { return nil }
            return RemoteAgentScan.parse(String(decoding: data, as: UTF8.self))
        }.value
    }

    private static nonisolated func scan() async -> Counts {
        await Task.detached(priority: .utility) {
            var counts = Counts()
            guard let output = commandNames() else { return counts }
            for line in output.split(separator: "\n") {
                let columns = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
                guard columns.count == 2, let pid = Int32(columns[0]) else { continue }
                let path = String(columns[1])
                switch (path as NSString).lastPathComponent {
                case "claude": counts.claude += 1
                case "codex":
                    let threads = openCodexThreads(pid: pid)
                    counts.codex += path.contains(".app/") ? threads : max(threads, 1)
                case "cursor-agent": counts.cursor += 1
                case "opencode": counts.opencode += 1
                case "gemini", "antigravity": counts.gemini += 1
                case "node" where nodeRunsGemini(pid: pid): counts.gemini += 1
                default: break
                }
            }
            return counts
        }.value
    }

    /// Codex keeps each loaded thread's `rollout-*.jsonl` open while it runs.
    private static nonisolated func openCodexThreads(pid: Int32) -> Int {
        let bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard bytes > 0 else { return 0 }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(bytes) / stride)
        let used = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, &fds, bytes)
        guard used > 0 else { return 0 }
        var paths = Set<String>()
        for fd in fds.prefix(Int(used) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: info.pvip.vip_path) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
            let name = (path as NSString).lastPathComponent
            if name.hasPrefix("rollout-"), name.hasSuffix(".jsonl") { paths.insert(path) }
        }
        return paths.count
    }

    /// Read argv[1] for Node's npm launchers. KERN_PROCARGS2 preserves spaces
    /// in paths. The argv header and executable path precede the arguments.
    private static nonisolated func nodeRunsGemini(pid: Int32) -> Bool {
        var request = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&request, u_int(request.count), nil, &size, nil, 0) == 0, size > 4 else { return false }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&request, u_int(request.count), &bytes, &size, nil, 0) == 0, size > 4,
              bytes.withUnsafeBytes({ $0.loadUnaligned(as: Int32.self) }) > 1,
              let executableEnd = bytes[4..<size].firstIndex(of: 0),
              let argvStart = bytes[executableEnd..<size].firstIndex(where: { $0 != 0 }),
              let argvZeroEnd = bytes[argvStart..<size].firstIndex(of: 0),
              let scriptEnd = bytes[(argvZeroEnd + 1)..<size].firstIndex(of: 0)
        else { return false }
        let script = String(decoding: bytes[(argvZeroEnd + 1)..<scriptEnd], as: UTF8.self)
        return (script as NSString).lastPathComponent == "gemini"
            || (script.contains("/@google/gemini-cli/") && script.hasSuffix("/gemini.js"))
    }

    private static nonisolated func commandNames() -> String? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/ps")
        task.arguments = ["-Aww", "-o", "pid=", "-o", "comm="]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        return String(data: data, encoding: .utf8)
    }
}
