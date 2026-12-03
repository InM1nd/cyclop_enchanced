import Foundation

/// One machine's vitals for the System idle screen: what btop shows at a
/// glance, sampled by Cyclop itself instead of scraping a terminal.
public struct HostStats: Equatable, Sendable {
    public struct Process: Equatable, Sendable {
        public var name: String
        /// Percent of one core, like `top`.
        public var cpu: Double
        public var memory: UInt64

        public init(name: String, cpu: Double, memory: UInt64) {
            self.name = name
            self.cpu = cpu
            self.memory = memory
        }
    }

    public var name: String
    /// Busy share of each core, 0...1.
    public var cores: [Double] = []
    public var memoryUsed: UInt64 = 0
    public var memoryTotal: UInt64 = 0
    public var swapUsed: UInt64 = 0
    public var swapTotal: UInt64 = 0
    /// Bytes per second.
    public var netIn: Double = 0
    public var netOut: Double = 0
    public var diskUsed: UInt64 = 0
    public var diskTotal: UInt64 = 0
    public var load: [Double] = []
    public var uptime: Double = 0
    public var processes: [Process] = []

    public init(name: String) { self.name = name }

    public var cpu: Double { cores.isEmpty ? 0 : cores.reduce(0, +) / Double(cores.count) }
}

/// Reads a Linux machine's vitals over `ssh host sh -s`. The script samples
/// twice a second apart, so one round trip gives rates without any state
/// kept between polls.
public enum RemoteSystemScan {
    public static let script = #"""
    net() { awk 'NR>2 { sub(/^ */, ""); split($0, a, /[: ]+/); if (a[1] != "lo") { r += a[2]; t += a[10] } } END { printf "%.0f %.0f", r, t }' /proc/net/dev; }
    c1=$(grep '^cpu' /proc/stat); n1=$(net); p1=$(cat /proc/[0-9]*/stat 2>/dev/null)
    sleep 1
    c2=$(grep '^cpu' /proc/stat); n2=$(net); p2=$(cat /proc/[0-9]*/stat 2>/dev/null)
    echo "host $(hostname)"
    echo "hz $(getconf CLK_TCK)"
    printf '%s\n' "$c1" | sed 's/^/a /'
    printf '%s\n' "$c2" | sed 's/^/b /'
    echo "net $n1 $n2"
    echo "mem $(awk '/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/ { printf "%s ", $2 }' /proc/meminfo)"
    df -Pk / | awk 'NR==2 { print "disk", $2, $3 }'
    echo "load $(cut -d' ' -f1-3 /proc/loadavg)"
    echo "uptime $(cut -d' ' -f1 /proc/uptime)"
    { printf '%s\n' "$p1" | sed 's/^/a /'; printf '%s\n' "$p2" | sed 's/^/b /'; } | awk -v page="$(getconf PAGESIZE)" '
      { tag = $1; line = substr($0, 3); pid = line + 0
        name = line; sub(/^[0-9]+ \(/, "", name); sub(/\) [A-Za-z] .*$/, "", name)
        rest = line; sub(/^.*\) /, "", rest); split(rest, f, " ")
        if (tag == "a") a[pid] = f[12] + f[13]; else { b[pid] = f[12] + f[13]; n[pid] = name; m[pid] = f[22] * page } }
      END { for (p in b) if ((p in a) && b[p] > a[p]) print "proc", b[p] - a[p], m[p], n[p] }' | sort -k2 -nr | head -5
    echo end
    """#

    public static func parse(_ output: String) -> HostStats? {
        var stats = HostStats(name: "")
        var first: [String: [UInt64]] = [:], second: [String: [UInt64]] = [:]
        var order: [String] = []
        var hz = 100.0
        var net: [Double] = []
        var ticks: [(name: String, ticks: Double, memory: UInt64)] = []
        var ended = false
        for line in output.split(separator: "\n") {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
            guard let tag = fields.first else { continue }
            let values = fields.dropFirst()
            switch tag {
            case "host": stats.name = values.joined(separator: " ")
            case "hz": hz = Double(values.first ?? "") ?? 100
            case "a", "b":
                guard let cpu = values.first, cpu.hasPrefix("cpu") else { continue }
                let numbers = values.dropFirst().compactMap { UInt64($0) }
                if tag == "a" { first[cpu] = numbers; order.append(cpu) } else { second[cpu] = numbers }
            case "net": net = values.compactMap(Double.init)
            case "mem":
                let kb = values.compactMap { UInt64($0) }.map { $0 * 1024 }
                guard kb.count == 4 else { continue }
                stats.memoryTotal = kb[0]
                stats.memoryUsed = kb[0] - min(kb[0], kb[1])
                stats.swapTotal = kb[2]
                stats.swapUsed = kb[2] - min(kb[2], kb[3])
            case "disk":
                let kb = values.compactMap { UInt64($0) }
                guard kb.count == 2 else { continue }
                stats.diskTotal = kb[0] * 1024
                stats.diskUsed = kb[1] * 1024
            case "load": stats.load = values.compactMap(Double.init)
            case "uptime": stats.uptime = Double(values.first ?? "") ?? 0
            case "proc":
                guard values.count >= 3, let t = Double(values[values.startIndex]),
                      let memory = UInt64(values[values.startIndex + 1]) else { continue }
                ticks.append((values.dropFirst(2).joined(separator: " "), t, memory))
            case "end": ended = true
            default: continue
            }
        }
        guard ended, let a = first["cpu"], let b = second["cpu"] else { return nil }
        stats.cores = order.filter { $0 != "cpu" }.compactMap { name in
            guard let a = first[name], let b = second[name] else { return nil }
            return busy(a, b)
        }
        // Elapsed time from the aggregate counters, per core, in seconds.
        let elapsedTicks = Double(b.reduce(0, +) &- a.reduce(0, +)) / Double(max(stats.cores.count, 1))
        let seconds = elapsedTicks > 0 ? elapsedTicks / hz : 1
        if net.count == 4 {
            stats.netIn = max(0, net[2] - net[0]) / seconds
            stats.netOut = max(0, net[3] - net[1]) / seconds
        }
        stats.processes = ticks.map { .init(name: $0.name, cpu: $0.ticks / hz / seconds * 100, memory: $0.memory) }
        return stats
    }

    /// Busy share between two `/proc/stat` cpu rows: everything but idle and
    /// iowait.
    static func busy(_ a: [UInt64], _ b: [UInt64]) -> Double {
        guard a.count >= 5, b.count == a.count else { return 0 }
        let total = Double(b.reduce(0, +) &- a.reduce(0, +))
        let idle = Double((b[3] + b[4]) &- (a[3] + a[4]))
        return total > 0 ? min(1, max(0, (total - idle) / total)) : 0
    }
}
