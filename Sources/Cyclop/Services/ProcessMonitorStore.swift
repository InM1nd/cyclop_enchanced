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
    }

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
            let counts = await Self.scan()
            claudeCount = counts.claude
            codexCount = counts.codex
            cursorCount = counts.cursor
            opencodeCount = counts.opencode
            geminiCount = counts.gemini
        }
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
