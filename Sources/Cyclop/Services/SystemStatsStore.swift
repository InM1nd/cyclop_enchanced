import CyclopLogic
import Darwin
import Foundation

/// Vitals for the System idle screen: this Mac, sampled locally, and every
/// remote agent host (Settings → Usage), read over the same SSH control
/// connection the agent scan uses. Samples every couple of seconds while
/// that screen is up, and slowly in the background while it is the chosen
/// screen, so its graphs open already full.
@MainActor
final class SystemStatsStore: ObservableObject {
    struct Host: Equatable {
        var stats: HostStats
        var online: Bool
        var series = Series()
    }

    /// Recent samples for the graphs, with when each was taken. Kept here
    /// rather than in the page, so reopening the screen picks up where it
    /// left off.
    struct Series: Equatable {
        static let keep: TimeInterval = 12 * 60
        var times: [Double] = []
        var cpu: [Double] = []
        var netIn: [Double] = []
        var netOut: [Double] = []

        mutating func add(_ stats: HostStats, at date: Date = Date()) {
            let now = date.timeIntervalSince1970
            times.append(now)
            cpu.append(stats.cpu)
            netIn.append(stats.netIn)
            netOut.append(stats.netOut)
            let stale = times.prefix { now - $0 > Self.keep }.count
            if stale > 0 {
                times.removeFirst(stale)
                cpu.removeFirst(stale)
                netIn.removeFirst(stale)
                netOut.removeFirst(stale)
            }
        }
    }

    enum Rate {
        case off, background, live

        var local: TimeInterval { self == .live ? 2 : 10 }
        var remote: TimeInterval { self == .live ? 3 : 10 }
    }

    @Published private(set) var hosts: [Host] = []

    private var local: HostStats?
    private var remote: [String: (stats: HostStats, at: Date)] = [:]
    private var remoteInFlight: Set<String> = []
    private var series: [String: Series] = [:]
    private var previousTicks: [[UInt64]] = []
    private var previousNet: (bytesIn: UInt64, bytesOut: UInt64, at: Date)?
    private var timer: Timer?

    private var rate = Rate.off
    private static let remoteOfflineAfter: TimeInterval = 30

    func setRate(_ next: Rate) {
        guard next != rate else { return }
        rate = next
        timer?.invalidate()
        timer = nil
        guard next != .off else { return }
        tick()
        let timer = Timer(timeInterval: next.local, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func tick() {
        sampleLocal()
        let hosts = RemoteAgentScan.hosts(in: UserDefaults.standard.string(forKey: ProcessMonitorStore.remoteHostsKey) ?? "")
        remote = remote.filter { hosts.contains($0.key) }
        for host in hosts where !remoteInFlight.contains(host) {
            if let last = remote[host]?.at, Date().timeIntervalSince(last) < rate.remote - 0.5 { continue }
            remoteInFlight.insert(host)
            Task {
                let stats = await Self.scanRemote(host: host)
                remoteInFlight.remove(host)
                if let stats {
                    remote[host] = (stats, Date())
                    series[host, default: Series()].add(stats)
                }
                publish(hosts: hosts)
            }
        }
        publish(hosts: hosts)
    }

    private func publish(hosts names: [String]) {
        var next: [Host] = []
        if let local { next.append(Host(stats: local, online: true, series: series[local.name] ?? Series())) }
        let now = Date()
        for name in names {
            if let entry = remote[name] {
                var stats = entry.stats
                stats.name = name
                next.append(Host(stats: stats, online: now.timeIntervalSince(entry.at) < Self.remoteOfflineAfter, series: series[name] ?? Series()))
            } else {
                next.append(Host(stats: HostStats(name: name), online: false))
            }
        }
        if next != hosts { hosts = next }
    }

    // MARK: - This Mac

    private func sampleLocal() {
        var stats = HostStats(name: Host.localName)
        let ticks = Self.coreTicks()
        let measured = ticks.count == previousTicks.count
        if measured {
            stats.cores = zip(previousTicks, ticks).map { old, new in
                let busy = Double((new[0] &+ new[1] &+ new[3]) &- (old[0] &+ old[1] &+ old[3]))
                let total = busy + Double(new[2] &- old[2])
                return total > 0 ? min(1, max(0, busy / total)) : 0
            }
        } else {
            stats.cores = Array(repeating: 0, count: ticks.count)
        }
        previousTicks = ticks

        stats.memoryTotal = ProcessInfo.processInfo.physicalMemory
        stats.memoryUsed = Self.memoryUsed()
        (stats.swapUsed, stats.swapTotal) = Self.swap()

        let now = Date()
        let net = Self.networkBytes()
        if let previous = previousNet {
            let seconds = max(now.timeIntervalSince(previous.at), 0.1)
            // A 32-bit interface counter wrapping reads as a drop: skip it.
            if net.bytesIn >= previous.bytesIn { stats.netIn = Double(net.bytesIn - previous.bytesIn) / seconds }
            if net.bytesOut >= previous.bytesOut { stats.netOut = Double(net.bytesOut - previous.bytesOut) / seconds }
        }
        previousNet = (net.bytesIn, net.bytesOut, now)

        if let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [.volumeTotalCapacityKey, .volumeAvailableCapacityForImportantUsageKey]),
           let total = values.volumeTotalCapacity, let free = values.volumeAvailableCapacityForImportantUsage {
            stats.diskTotal = UInt64(total)
            stats.diskUsed = UInt64(max(0, Int64(total) - free))
        }
        var load = [Double](repeating: 0, count: 3)
        if getloadavg(&load, 3) == 3 { stats.load = load }
        stats.uptime = ProcessInfo.processInfo.systemUptime
        stats.processes = local?.processes ?? []
        local = stats
        if measured { series[stats.name, default: Series()].add(stats) }

        Task {
            let processes = await Self.topProcesses()
            local?.processes = processes
        }
    }

    /// user, system, idle, nice ticks per core.
    private static func coreTicks() -> [[UInt64]] {
        var count: natural_t = 0
        var info: processor_info_array_t?
        var infoCount: mach_msg_type_number_t = 0
        guard host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &count, &info, &infoCount) == KERN_SUCCESS,
              let info else { return [] }
        defer {
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info), vm_size_t(Int(infoCount) * MemoryLayout<integer_t>.stride))
        }
        let states = Int(CPU_STATE_MAX)
        return (0..<Int(count)).map { core in
            (0..<4).map { UInt64(UInt32(bitPattern: info[core * states + $0])) }
        }
    }

    /// Same reckoning as the Memory tab: active + wired + compressed.
    private static func memoryUsed() -> UInt64 {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let pages = UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
        return pages * UInt64(vm_kernel_page_size)
    }

    private static func swap() -> (used: UInt64, total: UInt64) {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return (0, 0) }
        return (usage.xsu_used, usage.xsu_total)
    }

    /// Physical interfaces only (`en*`): tunnels such as Tailscale's utun
    /// carry the same bytes again.
    private static func networkBytes() -> (bytesIn: UInt64, bytesOut: UInt64) {
        var bytesIn: UInt64 = 0, bytesOut: UInt64 = 0
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return (0, 0) }
        defer { freeifaddrs(first) }
        var cursor = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            guard entry.pointee.ifa_addr?.pointee.sa_family == UInt8(AF_LINK),
                  String(cString: entry.pointee.ifa_name).hasPrefix("en"),
                  let data = entry.pointee.ifa_data?.assumingMemoryBound(to: if_data.self) else { continue }
            bytesIn &+= UInt64(data.pointee.ifi_ibytes)
            bytesOut &+= UInt64(data.pointee.ifi_obytes)
        }
        return (bytesIn, bytesOut)
    }

    /// `ps -r` sorts by recent CPU; `-c` gives the bare executable name.
    private static nonisolated func topProcesses() async -> [HostStats.Process] {
        await Task.detached(priority: .utility) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/bin/ps")
            task.arguments = ["-Acr", "-o", "pcpu=", "-o", "rss=", "-o", "comm="]
            let pipe = Pipe()
            task.standardOutput = pipe
            task.standardError = FileHandle.nullDevice
            guard (try? task.run()) != nil else { return [] }
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            return String(decoding: data, as: UTF8.self).split(separator: "\n").prefix(5).compactMap { line in
                let columns = line.split(maxSplits: 2, whereSeparator: \.isWhitespace)
                guard columns.count == 3, let cpu = Double(columns[0]), let rss = UInt64(columns[1]) else { return nil }
                return HostStats.Process(name: String(columns[2]), cpu: cpu, memory: rss * 1024)
            }
        }.value
    }

    private static nonisolated func scanRemote(host: String) async -> HostStats? {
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
            input.fileHandleForWriting.write(Data(RemoteSystemScan.script.utf8))
            try? input.fileHandleForWriting.close()
            let watchdog = DispatchWorkItem { if task.isRunning { task.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 10, execute: watchdog)
            let data = output.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            watchdog.cancel()
            guard task.terminationStatus == 0 else { return nil }
            return RemoteSystemScan.parse(String(decoding: data, as: UTF8.self))
        }.value
    }
}

extension SystemStatsStore.Host {
    static let localName = Foundation.Host.current().localizedName ?? "Mac"

    /// What the page reads.
    var json: [String: Any] {
        [
            "name": stats.name,
            "online": online,
            "cores": stats.cores.map { ($0 * 1000).rounded() / 1000 },
            "memUsed": stats.memoryUsed,
            "memTotal": stats.memoryTotal,
            "swapUsed": stats.swapUsed,
            "swapTotal": stats.swapTotal,
            "netIn": stats.netIn.rounded(),
            "netOut": stats.netOut.rounded(),
            "diskUsed": stats.diskUsed,
            "diskTotal": stats.diskTotal,
            "load": stats.load,
            "uptime": stats.uptime.rounded(),
            "historyTimes": series.times.map { ($0 * 10).rounded() / 10 },
            "cpuHistory": series.cpu.map { ($0 * 1000).rounded() / 1000 },
            "netInHistory": series.netIn.map { $0.rounded() },
            "netOutHistory": series.netOut.map { $0.rounded() },
            "procs": stats.processes.map { ["name": $0.name, "cpu": ($0.cpu * 10).rounded() / 10, "mem": $0.memory] },
        ]
    }
}
