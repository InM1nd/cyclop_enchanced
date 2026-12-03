import CyclopLogic
import Foundation

/// Assertions that do not need XCTest — Command Line Tools have no test SDK,
/// and CI should still catch a glow/grid regression without a full Xcode.
@main
enum CyclopLogicCheck {
    static func main() {
        var failed = 0

        func expect(_ cond: Bool, _ name: String) {
            if cond { return }
            FileHandle.standardError.write(Data("fail: \(name)\n".utf8))
            failed += 1
        }

        expect(
            MemoryGlow.notch(
                pressureIsRed: false,
                glowFromPercent: false,
                usedPercent: 99,
                yellowAt: 90,
                redAt: 95
            ) == .normal,
            "yellow pressure leaves the notch dark"
        )
        expect(
            MemoryGlow.notch(
                pressureIsRed: true,
                glowFromPercent: false,
                usedPercent: 10,
                yellowAt: 90,
                redAt: 95
            ) == .critical,
            "red pressure lights the notch"
        )
        expect(
            MemoryGlow.notch(
                pressureIsRed: false,
                glowFromPercent: false,
                usedPercent: 92,
                yellowAt: 90,
                redAt: 95
            ) == .normal,
            "percent is ignored until switched on"
        )
        expect(
            MemoryGlow.notch(
                pressureIsRed: false,
                glowFromPercent: true,
                usedPercent: 92,
                yellowAt: 90,
                redAt: 95
            ) == .warn,
            "percent yellow when enabled"
        )
        expect(
            MemoryGlow.notch(
                pressureIsRed: false,
                glowFromPercent: true,
                usedPercent: 96,
                yellowAt: 90,
                redAt: 95
            ) == .critical,
            "percent red outranks yellow"
        )
        expect(
            MemoryGlow.notch(
                pressureIsRed: true,
                glowFromPercent: true,
                usedPercent: 92,
                yellowAt: 90,
                redAt: 95
            ) == .critical,
            "pressure red outranks percent yellow"
        )

        expect(UsageGrid.rows(for: 1) == 1 && UsageGrid.columns(for: 1) == 1, "1 → 1×1")
        expect(UsageGrid.rows(for: 2) == 1 && UsageGrid.columns(for: 2) == 2, "2 → 1×2")
        expect(UsageGrid.rows(for: 3) == 1 && UsageGrid.columns(for: 3) == 3, "3 → 1×3")
        expect(UsageGrid.rows(for: 4) == 2 && UsageGrid.columns(for: 4) == 2, "4 → 2×2")
        expect(UsageGrid.rows(for: 5) == 2 && UsageGrid.columns(for: 5) == 3, "5 → 2×3")

        let english = Locale(identifier: "en_US")
        expect(CodexCreditBalance.formatted("2482.5962375000", locale: english) == "2,482.60", "Codex balance rounds to two places")
        expect(CodexCreditBalance.formatted("0", locale: english) == "0.00", "Codex zero balance")
        expect(CodexCreditBalance.formatted("Unlimited", locale: english) == "Unlimited", "Codex text balance is preserved")

        let antigravityResponse = #"""
        {"response":{"groups":[
          {"displayName":"Gemini Models","buckets":[
            {"window":"weekly","remainingFraction":0.75},
            {"window":"5h","remainingFraction":0,"resetTime":"2026-12-01T16:47:35.123Z"}
          ]},
          {"displayName":"Claude and GPT models","buckets":[
            {"window":"weekly","remainingFraction":1},
            {"window":"5h"}
          ]},
          {"displayName":"Empty group","buckets":[{"window":"5h","remainingFraction":1.5}]}
        ]}}
        """#
        let antigravity = try? JSONDecoder().decode(AntigravityQuota.self, from: Data(antigravityResponse.utf8))
        let antigravityGroups = antigravity?.groups ?? []
        expect(antigravityGroups.map(\.displayName) == ["Gemini Models", "Claude and GPT models"], "Antigravity keeps model groups with valid quotas")
        let geminiWindows = antigravityGroups.first?.windows ?? []
        expect(geminiWindows.map(\.period) == [.fiveHours, .weekly], "Antigravity orders five-hour before weekly")
        expect(geminiWindows.compactMap(\.usedPercent) == [100, 25], "Antigravity converts remaining fraction to used percent")
        expect(geminiWindows.first?.resetsAt != nil && geminiWindows.last?.resetsAt == nil, "Antigravity preserves real reset timestamps")
        expect(antigravityGroups.last?.windows.compactMap(\.usedPercent) == [0], "Antigravity skips absent fractions and preserves a full quota")

        // Google's own endpoint: top-level groups, and it can omit Gemini.
        let cloudResponse = #"{"groups":[{"displayName":"Claude and GPT models","buckets":[{"window":"5h","remainingFraction":0.5}]}]}"#
        let cloud = try? JSONDecoder().decode(AntigravityQuota.self, from: Data(cloudResponse.utf8))
        let firstSeen = Date(timeIntervalSince1970: 1_800_000_000)
        let remembered = antigravity?.merged(over: nil, at: firstSeen)
        let roundTrip = (try? JSONEncoder().encode(remembered)).flatMap { try? JSONDecoder().decode(AntigravityQuota.self, from: $0) }
        let later = firstSeen.addingTimeInterval(3600)
        let merged = cloud?.merged(over: roundTrip, at: later)
        expect(merged?.groups.map(\.displayName) == ["Gemini Models", "Claude and GPT models"], "Antigravity keeps remembered groups in their order")
        expect(merged?.groups.first?.updatedAt == firstSeen && merged?.groups.last?.updatedAt == later, "Antigravity stamps live groups only")
        expect(merged?.groups.last?.windows.compactMap(\.usedPercent) == [50], "Antigravity prefers the live group")
        let afterReset = geminiWindows.first?.resetsAt?.addingTimeInterval(1) ?? .distantFuture
        expect(geminiWindows.first?.usedPercent(at: afterReset) == 0, "Antigravity treats a passed reset as fresh")
        let stale = cloud?.merged(over: roundTrip, at: firstSeen.addingTimeInterval(9 * 86_400))
        expect(stale?.groups.map(\.displayName) == ["Claude and GPT models"], "Antigravity forgets groups older than a week")

        // Stored token: outer{1: key, 2: {1: base64(inner{1: access, 2: "Bearer", 3: refresh})}}
        func field(_ number: UInt8, _ payload: [UInt8]) -> [UInt8] { [number << 3 | 2, UInt8(payload.count)] + payload }
        let inner = field(1, Array("ya29.access".utf8)) + field(2, Array("Bearer".utf8)) + field(3, Array("1//refresh-Token_x".utf8)) + [4 << 3, 7]
        let wrapped = field(1, field(1, Array("oauthTokenInfoSentinelKey".utf8)) + field(2, field(1, Array(Data(inner).base64EncodedString().utf8))))
        expect(AntigravityCredentials.refreshToken(inStoredValue: Data(wrapped).base64EncodedString()) == "1//refresh-Token_x", "Antigravity refresh token found through nested base64")
        expect(AntigravityCredentials.refreshToken(inStoredValue: "not base64!") == nil, "Antigravity token parse rejects junk")

        let fakeSecret = "GOCSPX-" + String(repeating: "aB3_", count: 7)
        let binary = Data("\u{0}junk123456-abcdefghijklmnopqrstuvwxyz012345.apps.googleusercontent.comtail\(fakeSecret)NEXTSTRING-x.apps.googleusercontent.com".utf8)
        let clients = AntigravityCredentials.oauthClients(in: binary)
        expect(clients.ids == ["123456-abcdefghijklmnopqrstuvwxyz012345.apps.googleusercontent.com"], "Antigravity client ID scan stops at non-ID bytes")
        expect(clients.secrets == [fakeSecret], "Antigravity secret scan takes exactly 35 characters")

        let remote = RemoteAgentScan.parse("motd noise\nagents claude=2 codex=1 cursor=0 opencode=0 gemini=3\n")
        expect(remote?["claude"] == 2 && remote?["codex"] == 1 && remote?["gemini"] == 3, "Remote scan parses agent counts")
        expect(RemoteAgentScan.parse("bash: sh: not found") == nil, "Remote scan rejects output without counts")
        expect(RemoteAgentScan.hosts(in: " devbox, pc2 ") == ["devbox", "pc2"], "Remote hosts split on commas and spaces")

        let disk: Int64 = 500_000_000_000 // threshold 25 GB
        let low = LowDiskSpace.check(free: 20_000_000_000, capacity: disk, notified: false)
        expect(low.notify && low.notified, "Low disk space notifies on crossing the line")
        expect(!LowDiskSpace.check(free: 18_000_000_000, capacity: disk, notified: true).notify, "Low disk space stays quiet once notified")
        expect(LowDiskSpace.check(free: 27_000_000_000, capacity: disk, notified: true).notified, "Low disk space keeps the notice inside the margin")
        expect(!LowDiskSpace.check(free: 31_000_000_000, capacity: disk, notified: true).notified, "Low disk space re-arms past the margin")
        expect(LowDiskSpace.threshold(capacity: 100_000_000_000) == 10_000_000_000, "Low disk space floor is 10 GB")

        let builds = ["Tandem-0.1.16-arm64.dmg", "Tandem-0.1.17-arm64.dmg", "Tandem-0.1.9-arm64.dmg",
                      "Tandem-0.1.16-arm64.zip", "Tandem-0.1.17-arm64.zip", "Cyclop-0.12.7.dmg", "notes-1.2.txt", "Other-v2.0.pkg"]
        expect(ReleaseBuilds.superseded(builds) == ["Tandem-0.1.16-arm64.dmg", "Tandem-0.1.16-arm64.zip", "Tandem-0.1.9-arm64.dmg"],
               "Release builds keep the newest of each build and ignore lone or non-package files")
        expect(ReleaseBuilds.superseded(["App-1.10.0.dmg", "App-1.9.0.dmg"]) == ["App-1.9.0.dmg"], "Release builds compare versions numerically")

        expect(AppVersion.isNewer("v0.10.0", than: "0.9.0"), "0.10.0 newer than 0.9.0")
        expect(!AppVersion.isNewer("v0.7.0", than: "0.7.0"), "same version is not newer")
        expect(!AppVersion.isNewer("0.6.9", than: "0.7.0"), "older is not newer")

        // Limit reset parsing, grouping & urgency
        expect(LimitResetSummary.parseISO8601("2026-12-01T16:00:00.021724+00:00") != nil, "ISO8601 fractional date parses")
        expect(LimitResetSummary.parseISO8601("2026-12-10T22:00:00+00:00") != nil, "ISO8601 plain date parses")
        expect(
            LimitResetSummary.scopeForClaude(
                clears: ["five_hour", "seven_day", "seven_day_overage_included"],
                label: "One full limit reset (November 2026)"
            ) == .full,
            "Claude full reset scope"
        )
        expect(
            LimitResetSummary.scopeForClaude(
                clears: ["five_hour", "seven_day_overage_included"],
                label: "New model launch: one more Fable reset at 6 months' tenure"
            ) == .named("Fable"),
            "Claude named model reset scope"
        )
        expect(
            LimitResetSummary.scopeForCodex(title: "Full reset (Weekly + 5 hr)") == .full,
            "Codex full reset scope"
        )

        let now = Date(timeIntervalSince1970: 1_796_130_000)
        let in7h = now.addingTimeInterval(7 * 3600)
        let in10d = now.addingTimeInterval(10 * 86_400)
        let past = now.addingTimeInterval(-60)
        let utcCal: Calendar = {
            var c = Calendar(identifier: .gregorian)
            c.timeZone = TimeZone(secondsFromGMT: 0)!
            return c
        }()

        let summary = LimitResetSummary.build(
            grants: [
                LimitResetGrant(scope: .named("Fable"), count: 1, expiresAt: in10d),
                LimitResetGrant(scope: .full, count: 1, expiresAt: in7h),
                LimitResetGrant(scope: .named("Fable"), count: 1, expiresAt: in10d.addingTimeInterval(600)),
                LimitResetGrant(scope: .full, count: 1, expiresAt: past),
            ],
            now: now
        )
        expect(summary?.totalCount == 3, "expired grants dropped from total")
        expect(summary?.earliestExpiry == in7h, "grants sorted soonest-first")
        let urgent = summary?.expiringSoon(now: now)
        expect(urgent?.count == 1 && urgent?.earliest == in7h, "urgent expiry within 24h detected")
        let grouped = summary?.groupedGrants(calendar: utcCal) ?? []
        expect(
            grouped.count == 2 && grouped[0].scope == .full && grouped[0].count == 1
                && grouped[1].scope == .named("Fable") && grouped[1].count == 2,
            "same-day same-scope grants grouped"
        )
        expect(
            LimitResetSummary.build(grants: [], reportedAvailableCount: 2, now: now)?.totalCount == 2,
            "reported available_count fallback preserved"
        )
        expect(
            LimitResetSummary.build(grants: [], reportedAvailableCount: 0, now: now) == nil,
            "zero available resets returns nil"
        )
        expect(
            summary?.active(at: in7h.addingTimeInterval(60))?.totalCount == 2,
            "active(at:) drops newly expired grant"
        )

        let systemOutput = """
        host box
        hz 100
        a cpu  100 0 100 800 0 0 0 0 0 0
        a cpu0 50 0 50 400 0 0 0 0 0 0
        a cpu1 50 0 50 400 0 0 0 0 0 0
        b cpu  200 0 150 850 0 0 0 0 0 0
        b cpu0 140 0 60 400 0 0 0 0 0 0
        b cpu1 60 0 90 450 0 0 0 0 0 0
        net 1000 500 3000 1500
        mem 1000 250 400 100
        disk 2000 500
        load 0.5 0.4 0.3
        uptime 120.5
        proc 50 4096 node server
        end
        """
        let system = RemoteSystemScan.parse(systemOutput)
        expect(system?.name == "box" && system?.cores.count == 2, "system scan reads host and cores")
        expect(system?.cores.first == 1 && system?.cores.last == 0.5, "system scan core busy share")
        expect(system?.netIn == 2000 && system?.netOut == 1000, "system scan net rate over one second")
        expect(system?.memoryUsed == 750 * 1024 && system?.swapUsed == 300 * 1024, "system scan memory and swap")
        expect(system?.processes.first == HostStats.Process(name: "node server", cpu: 50, memory: 4096), "system scan process share")
        expect(RemoteSystemScan.parse("host box\nhz 100") == nil, "system scan needs the end marker")

        if failed > 0 {
            FileHandle.standardError.write(Data("\(failed) checks failed\n".utf8))
            exit(1)
        }
        print("CyclopLogicCheck: ok")
    }
}
