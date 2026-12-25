import Carbon.HIToolbox
import CoreGraphics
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

        // DeskBeam — wire protocol v1
        func fits(_ size: (width: Int, height: Int), _ w: Int, _ h: Int) -> Bool { size.width == w && size.height == h }
        expect(fits(DeskBeamGeometry.fitSize(sourceWidth: 3024, sourceHeight: 1964, maxWidth: 2560, maxHeight: 1440), 2216, 1440), "fit keeps aspect inside a smaller box")
        expect(fits(DeskBeamGeometry.fitSize(sourceWidth: 1920, sourceHeight: 1080, maxWidth: 3840, maxHeight: 2160), 1920, 1080), "fit never upscales")
        expect(fits(DeskBeamGeometry.fitSize(sourceWidth: 1921, sourceHeight: 1081, maxWidth: 4000, maxHeight: 4000), 1920, 1080), "fit rounds down to even")
        expect(fits(DeskBeamGeometry.fitSize(sourceWidth: 3840, sourceHeight: 2160, maxWidth: 1920, maxHeight: 1200), 1920, 1080), "fit limited by width")
        expect(fits(DeskBeamGeometry.fitSize(sourceWidth: 1000, sourceHeight: 1, maxWidth: 100, maxHeight: 100), 100, 2), "fit floors at 2")
        expect(fits(DeskBeamGeometry.fitSize(sourceWidth: 0, sourceHeight: 0, maxWidth: 100, maxHeight: 100), 2, 2), "fit survives an empty source")
        expect(DeskBeamGeometry.aspectDiffers(width: 3024, height: 1964, otherWidth: 2560, otherHeight: 1440), "16:10 MacBook differs from a 16:9 PC")
        expect(!DeskBeamGeometry.aspectDiffers(width: 1920, height: 1080, otherWidth: 2560, otherHeight: 1440), "16:9 matches 16:9")
        expect(!DeskBeamGeometry.aspectDiffers(width: 1366, height: 768, otherWidth: 1920, otherHeight: 1080), "1366x768 counts as 16:9")
        expect(!DeskBeamGeometry.aspectDiffers(width: 3024, height: 1964, otherWidth: 0, otherHeight: 0), "unknown PC size never differs")

        let header = DeskBeamFrameHeader(flags: 0x01, timestampUs: 0x0102_0304_0506_0708, seq: 0xA0B0_C0D0)
        let packed = header.encoded()
        expect(packed.count == 13, "frame header is 13 bytes")
        expect([UInt8](packed) == [0x01, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0xA0, 0xB0, 0xC0, 0xD0], "frame header is big-endian")
        expect(DeskBeamFrameHeader(data: packed) == header && header.isKeyframe, "frame header round-trips")
        expect(DeskBeamFrameHeader(data: packed + Data([9, 9])) == header, "frame header ignores the payload after it")
        expect(DeskBeamFrameHeader(data: packed.prefix(12)) == nil, "frame header rejects short data")
        expect(!DeskBeamFrameHeader(flags: 0, timestampUs: 0, seq: 0).isKeyframe, "delta frame flag")

        let avcc = Data([0, 0, 0, 2, 0x65, 0xAA, 0, 0, 0, 3, 0x41, 0xBB, 0xCC])
        expect(DeskBeamH264.annexB(fromAVCC: avcc) == Data([0, 0, 0, 1, 0x65, 0xAA, 0, 0, 0, 1, 0x41, 0xBB, 0xCC]), "AVCC to Annex B")
        expect(DeskBeamH264.annexB(fromAVCC: Data([0, 0, 0, 5, 0x65])) == nil, "AVCC truncated NAL rejected")
        expect(DeskBeamH264.annexB(fromAVCC: Data([0, 0])) == nil, "AVCC truncated length rejected")
        expect(DeskBeamH264.annexB(fromAVCC: Data()) == Data(), "AVCC empty stays empty")
        expect(DeskBeamH264.annexB(fromAVCC: Data([0, 2, 0x65, 0x01]), lengthSize: 2) == Data([0, 0, 0, 1, 0x65, 0x01]), "AVCC 2-byte lengths")
        let sps = Data([0x67, 0x64, 0x00, 0x32, 0xAC])
        let pps = Data([0x68, 0xEE])
        expect(
            DeskBeamH264.prependingParameterSets(sps: sps, pps: pps, to: Data([0, 0, 0, 1, 0x65]))
                == Data([0, 0, 0, 1, 0x67, 0x64, 0x00, 0x32, 0xAC, 0, 0, 0, 1, 0x68, 0xEE, 0, 0, 0, 1, 0x65]),
            "keyframe gets SPS and PPS in front"
        )
        expect(DeskBeamH264.codecString(fromSPS: sps) == "avc1.640032", "codec string from SPS")
        expect(DeskBeamH264.codecString(fromSPS: Data([0x67, 0x42, 0xE0, 0x1F])) == "avc1.42e01f", "codec string is lowercase hex")
        expect(DeskBeamH264.codecString(fromSPS: Data([0x67, 0x64])) == nil, "codec string needs four bytes")

        expect(DeskBeamAuth.constantTimeEquals("abc", "abc") && !DeskBeamAuth.constantTimeEquals("abc", "abd") && !DeskBeamAuth.constantTimeEquals("abc", "abcd"), "constant-time compare")
        let secret = DeskBeamAuth.randomHex(bytes: 32)
        expect(secret.count == 64 && secret == secret.lowercased() && secret.allSatisfy(\.isHexDigit), "shared secret is 64 lowercase hex")
        expect(DeskBeamAuth.randomHex(bytes: 6).count == 12, "device id is 12 hex")

        // DeskBeam — wire protocol v3: secure transport. The vectors come
        // from the reference Noise implementation the PC uses (PROTOCOL.md).
        let psk = Data((0..<32).map { UInt8($0) })
        let prologue = DeskBeamHandshake.prologue(deviceId: "a1b2c3d4e5f6", clientId: "11111111-2222-3333-4444-555555555555", pairing: false)
        do {
            var pc = DeskBeamHandshake(prologue: prologue, psk: psk, ephemeral: try .init(rawRepresentation: Data(repeating: 0x11, count: 32)))
            var mac = DeskBeamHandshake(prologue: prologue, psk: psk, ephemeral: try .init(rawRepresentation: Data(repeating: 0x22, count: 32)))
            let first = try pc.initiate()
            expect(DeskBeamAuth.hex(first) == "7b4e909bbe7ffe44c465a220037d608ee35897d31ef972f07f74892cb0f73f13dbc910b9662e97085a33828df602684a", "Noise message 1 matches the vector")
            var (second, macSide) = try mac.respond(to: first)
            expect(DeskBeamAuth.hex(second) == "0faa684ed28867b97f4a6a2dee5df8ce974e76b7018e3f22a1c4cf2678570f207a69bb22fb0fa939ed1d5a88251d1dff", "Noise message 2 matches the vector")
            var pcSide = try pc.complete(with: second)
            expect(mac.handshakeHash == pc.handshakeHash && DeskBeamAuth.hex(mac.handshakeHash) == "535530bb03736507e468831115d58afcbab94f9f43ebcbc6b242beb016cf14ca", "Noise handshake hash matches the vector")
            let ping = Data(#"{"type":"ping"}"#.utf8)
            for (index, expected) in ["082d88d4422c972b41e7ffa77a56d77d7f890c1ebfc234771b03855f71206e60ee72113b", "43193a2b0ae5e77819c74a5b69d8d2e2d5c432084069c68a59bb3728b693d0872b44095f"].enumerated() {
                let sealed = try pcSide.seal(.json, ping)
                expect(DeskBeamAuth.hex(sealed) == expected, "transport PC to Mac #\(index) matches the vector")
                let opened = try macSide.open(sealed)
                expect(opened.kind == .json && opened.payload == ping, "transport PC to Mac #\(index) opens")
            }
            for (index, expected) in ["d94a3bf4886ea966885372e550e4ba45157b6c3f4fe148f10c641a521a9c152ed4cdd441", "471127a18eead68652092e30c276cd164106af634f8e9c41e2cd748b3f48a02d0973ab82"].enumerated() {
                let sealed = try macSide.seal(.json, ping)
                expect(DeskBeamAuth.hex(sealed) == expected, "transport Mac to PC #\(index) matches the vector")
                expect(try pcSide.open(sealed).payload == ping, "transport Mac to PC #\(index) opens")
            }
            // Around the chunk edge: 65519 plaintext bytes, 5 of them header.
            for size in [0, 65513, 65514, 65515, 2_000_000] {
                let payload = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31) })
                let sealed = try macSide.seal(.media, payload)
                let opened = try pcSide.open(sealed)
                expect(opened.kind == .media && opened.payload == payload, "\(size)-byte message survives the transport")
            }
            func refused(_ name: String, _ damage: (inout Data) -> Void) throws {
                var sender = pcSide, receiver = macSide
                var sealed = try sender.seal(.media, Data(count: 70_000))
                damage(&sealed)
                expect((try? receiver.open(sealed)) == nil, name)
            }
            try refused("a flipped bit is refused") { $0[100] ^= 1 }
            try refused("a frame cut at a chunk boundary is refused") { $0 = Data($0.prefix(65535)) }
            try refused("an empty frame is refused") { $0 = Data() }
            try refused("a frame shorter than its tag is refused") { $0 = Data($0.prefix(9)) }
            var early = pcSide, late = macSide
            _ = try early.seal(.json, ping)
            expect((try? late.open(try early.seal(.json, ping))) == nil, "a skipped message is refused")

            var stranger = DeskBeamHandshake(prologue: prologue, psk: Data(count: 32))
            var other = DeskBeamHandshake(prologue: DeskBeamHandshake.prologue(deviceId: "a1b2c3d4e5f6", clientId: "11111111-2222-3333-4444-555555555555", pairing: true), psk: psk)
            for (attempt, name) in [(try stranger.initiate(), "a wrong key is refused"), (try other.initiate(), "another prologue is refused"), (Data(count: 48), "a zero point is refused"), (Data(), "an empty handshake is refused")] {
                var victim = DeskBeamHandshake(prologue: prologue, psk: psk)
                expect((try? victim.respond(to: attempt)) == nil, name)
            }
        } catch {
            expect(false, "secure transport threw \(error)")
        }
        expect(DeskBeamAuth.hex(DeskBeamPairingCode.psk("K7QM2XWPD4NR")) == "54b8858a6d5781aa99adaf4b156d3bc5e6ced76ba960074591231a0515181179", "pairing key matches the vector")
        expect(DeskBeamPairingCode.grouped("K7QM2XWPD4NR") == "K7QM-2XWP-D4NR", "pairing code grouped")
        let codes = (0..<200).map { _ in DeskBeamPairingCode.random() }
        expect(codes.allSatisfy { $0.count == 12 && !$0.contains(where: { "01OILU".contains($0) }) } && Set(codes).count == 200, "pairing codes are 12 unambiguous characters")
        expect(DeskBeamAuth.unhex("00fFa0") == Data([0, 0xFF, 0xA0]) && DeskBeamAuth.unhex("abc") == nil && DeskBeamAuth.unhex("zz") == nil, "strict hex")

        // DeskBeam — Open PC: Annex B in, keys out
        let h264Unit = DeskBeamAnnexB.parse(Data([0, 0, 0, 1, 9, 0xF0, 0, 0, 0, 1, 0x67, 1, 2, 0, 0, 1, 0x68, 3, 0, 0, 0, 1, 0x65, 0xAA, 0, 0, 3, 1, 0xBB]), hevc: false)
        expect(h264Unit.parameterSets == [Data([0x67, 1, 2]), Data([0x68, 3])], "H.264 parameter sets split out")
        expect(h264Unit.sample == Data([0, 0, 0, 7, 0x65, 0xAA, 0, 0, 3, 1, 0xBB]), "H.264 slice length-prefixed, delimiter dropped, emulation byte kept")
        let hevcUnit = DeskBeamAnnexB.parse(Data([0, 0, 1, 0x44, 1, 7, 0, 0, 1, 0x40, 1, 8, 0, 0, 1, 0x42, 1, 9, 0, 0, 1, 0x26, 1, 5]), hevc: true)
        expect(hevcUnit.parameterSets == [Data([0x40, 1, 8]), Data([0x42, 1, 9]), Data([0x44, 1, 7])], "HEVC parameter sets in VPS, SPS, PPS order")
        expect(DeskBeamAnnexB.parse(Data([0, 0, 1, 0x67, 1]), hevc: false).parameterSets.isEmpty, "half a set is no set")
        expect(DeskBeamAnnexB.units(in: Data()).isEmpty && DeskBeamAnnexB.units(in: Data([1, 2, 3, 4])).isEmpty, "no start code, no units")
        expect(DeskBeamAnnexB.parse(Data([9, 9, 0, 0, 1, 0x41, 7]).dropFirst(2), hevc: false).sample == Data([0, 0, 0, 2, 0x41, 7]), "a slice of a larger buffer parses")
        expect(DeskBeamInputMap.pcCode(forKeyCode: 0x37, isISO: false) == "ControlLeft" && DeskBeamInputMap.pcCode(forKeyCode: 0x3B, isISO: false) == "MetaLeft" && DeskBeamInputMap.pcCode(forKeyCode: 0x3A, isISO: false) == "AltLeft", "Command is Control, Control is Windows, Option is Alt")
        expect(DeskBeamInputMap.pcCode(forKeyCode: 0x08, isISO: true) == "KeyC" && DeskBeamInputMap.pcCode(forKeyCode: 0x33, isISO: true) == "Backspace", "plain keys keep their place on the PC")
        expect(DeskBeamInputMap.pcCode(forKeyCode: 0x0A, isISO: true) == "Backquote" && DeskBeamInputMap.pcCode(forKeyCode: 0x32, isISO: true) == "IntlBackslash" && DeskBeamInputMap.pcCode(forKeyCode: 0x32, isISO: false) == "Backquote", "ISO keyboards swap the two corner keys back")

        // DeskBeam — wire protocol v2: audio and remote input
        let audio = DeskBeamAudioHeader(timestampUs: 0x0102_0304_0506_0708)
        let audioPacked = audio.encoded()
        expect([UInt8](audioPacked) == [0x80, 0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0xBB, 0x80, 0x02, 0x01], "audio header is 0x80, BE time, BE 48000, 2 ch, Int16LE")
        expect(DeskBeamAudioHeader(data: audioPacked + Data([1, 2])) == audio, "audio header round-trips")
        expect(DeskBeamAudioHeader(data: DeskBeamFrameHeader(flags: 1, timestampUs: 0, seq: 0).encoded()) == nil, "audio header rejects a video frame")
        expect(DeskBeamAudioHeader(data: audioPacked.prefix(12)) == nil, "audio header rejects short data")
        expect(audioPacked[0] & 0x80 != 0 && DeskBeamFrameHeader(flags: 1, timestampUs: 0, seq: 0).encoded()[0] & 0x80 == 0, "top bit tells audio from video")

        func int16s(_ data: Data) -> [Int16] {
            stride(from: 0, to: data.count, by: 2).map { Int16(bitPattern: UInt16(data[$0]) | UInt16(data[$0 + 1]) << 8) }
        }
        let left: [Float] = [0, 1, -1, 0.5, 2, -3, .nan]
        let right: [Float] = [0.25, -0.25, 0, -0.5, 0, 0, 0]
        let planar = left.withUnsafeBufferPointer { l in
            right.withUnsafeBufferPointer { r in
                DeskBeamPCM.int16Interleaved([(l.baseAddress!, 1), (r.baseAddress!, 1)], frames: left.count)
            }
        }
        expect(int16s(planar) == [0, 8192, 32767, -8192, -32767, 0, 16384, -16384, 32767, 0, -32767, 0, 0, 0], "planar float to interleaved Int16, clipped, NaN silent")
        expect([UInt8](planar.prefix(4)) == [0x00, 0x00, 0x00, 0x20], "PCM is little-endian")
        let interleaved: [Float] = [0.5, -0.5, 1, -1]
        let fromInterleaved = interleaved.withUnsafeBufferPointer { b in
            DeskBeamPCM.int16Interleaved([(b.baseAddress!, 2), (b.baseAddress! + 1, 2)], frames: 2)
        }
        expect(int16s(fromInterleaved) == [16384, -16384, 32767, -32767], "interleaved float to Int16")
        let mono: [Float] = [0.5, -1]
        let fromMono = mono.withUnsafeBufferPointer { DeskBeamPCM.int16Interleaved([($0.baseAddress!, 1)], frames: 2) }
        expect(int16s(fromMono) == [16384, 16384, -32767, -32767], "mono is copied to both channels")
        expect(DeskBeamPCM.int16Interleaved([], frames: 10).isEmpty, "no channels, no PCM")

        let keys: [(String, Int)] = [
            ("KeyA", kVK_ANSI_A), ("KeyQ", kVK_ANSI_Q), ("KeyZ", kVK_ANSI_Z), ("Digit0", kVK_ANSI_0), ("Digit5", kVK_ANSI_5),
            ("Enter", kVK_Return), ("Backspace", kVK_Delete), ("Delete", kVK_ForwardDelete), ("Tab", kVK_Tab),
            ("Space", kVK_Space), ("Escape", kVK_Escape), ("ArrowLeft", kVK_LeftArrow), ("ArrowUp", kVK_UpArrow),
            ("PageDown", kVK_PageDown), ("Backquote", kVK_ANSI_Grave), ("BracketRight", kVK_ANSI_RightBracket),
            ("F1", kVK_F1), ("F12", kVK_F12), ("MetaLeft", kVK_Command), ("MetaRight", kVK_RightCommand),
            ("AltLeft", kVK_Option), ("ControlRight", kVK_RightControl), ("ShiftLeft", kVK_Shift), ("CapsLock", kVK_CapsLock),
            ("Numpad7", kVK_ANSI_Keypad7),
        ]
        for (code, key) in keys {
            expect(DeskBeamInputMap.keyCode(forDOMCode: code) == CGKeyCode(key), "DOM \(code) maps to its Mac key")
        }
        expect(DeskBeamInputMap.keyCode(forDOMCode: "KeyA") == 0x00 && DeskBeamInputMap.keyCode(forDOMCode: "Backspace") == 0x33 && DeskBeamInputMap.keyCode(forDOMCode: "Delete") == 0x75, "raw values for A, delete, forward delete")
        let letters = "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map { DeskBeamInputMap.keyCode(forDOMCode: "Key\($0)") }
        let digits = (0...9).map { DeskBeamInputMap.keyCode(forDOMCode: "Digit\($0)") }
        let fkeys = (1...12).map { DeskBeamInputMap.keyCode(forDOMCode: "F\($0)") }
        expect(Set(letters.compactMap { $0 }).count == 26 && Set(digits.compactMap { $0 }).count == 10 && Set(fkeys.compactMap { $0 }).count == 12, "every letter, digit and F-key maps to its own key")
        expect(DeskBeamInputMap.keyCode(forDOMCode: "KeyAA") == nil && DeskBeamInputMap.keyCode(forDOMCode: "keya") == nil, "unknown codes map to nothing")

        // DeskBeam — protocol v2.1: HEVC
        func bytes(_ hex: String) -> Data {
            Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(hex.dropFirst($0).prefix(2), radix: 16)! })
        }
        // Real parameter sets from this Mac's VideoToolbox HEVC encoder at 2560x1440.
        let hevcVPS = bytes("40010c01ffff016000000300b0000003000003009c170240")
        let hevcSPS = bytes("420101016000000300b0000003000003009ca001402005a16205ee45914bff2e7f13fa9a80808080")
        let hevcPPS = bytes("4401c06084bc14c9")
        expect(DeskBeamHEVC.nalType(hevcVPS) == DeskBeamHEVC.vpsType && DeskBeamHEVC.nalType(hevcSPS) == DeskBeamHEVC.spsType && DeskBeamHEVC.nalType(hevcPPS) == DeskBeamHEVC.ppsType, "HEVC parameter set NAL types")
        expect(DeskBeamHEVC.codecString(fromSPS: hevcSPS) == "hvc1.1.6.L156.B0", "HEVC codec string from a real SPS, emulation bytes stripped")
        // Low-latency rate control writes two sub-layers; the PTL starts in the same place.
        expect(DeskBeamHEVC.codecString(fromSPS: bytes("420103016000000300b0000003000003009c0000a001402005a1")) == "hvc1.1.6.L156.B0", "HEVC codec string with sub-layers")
        // Main 10, high tier, level 5.1, no constraint bytes.
        expect(DeskBeamHEVC.codecString(fromSPS: bytes("420101222000000000000000000099")) == "hvc1.2.4.H153", "HEVC codec string: Main 10, high tier, no constraints")
        expect(DeskBeamHEVC.codecString(fromSPS: bytes("42010101600000")) == nil, "HEVC codec string needs the whole PTL")
        expect(
            DeskBeamHEVC.prependingParameterSets(vps: Data([0x40, 0x01]), sps: Data([0x42, 0x01]), pps: Data([0x44, 0x01]), to: Data([0, 0, 0, 1, 0x26, 0x01]))
                == Data([0, 0, 0, 1, 0x40, 0x01, 0, 0, 0, 1, 0x42, 0x01, 0, 0, 0, 1, 0x44, 0x01, 0, 0, 0, 1, 0x26, 0x01]),
            "HEVC VPS + SPS + PPS in front of the IDR, Annex B"
        )

        let screen = CGRect(x: 1512, y: 0, width: 2560, height: 1440)
        expect(DeskBeamInputMap.point(x: 0.5, y: 0.5, in: screen) == CGPoint(x: 2792, y: 720), "input point in the middle of a display")
        expect(DeskBeamInputMap.point(x: 0, y: 0, in: screen) == CGPoint(x: 1512, y: 0), "input point at the origin")
        expect(DeskBeamInputMap.point(x: 1, y: 1, in: screen) == CGPoint(x: 4071, y: 1439), "input point stays on the display at the far edge")
        expect(DeskBeamInputMap.point(x: -4, y: 9, in: screen) == CGPoint(x: 1512, y: 1439), "input point is clamped")
        expect(DeskBeamInputMap.point(x: .nan, y: .infinity, in: screen) == CGPoint(x: 2792, y: 720), "non-finite input lands in the middle")

        // DeskBeam — protocol v2.3: cursor shape and LTR acks
        var fnv = DeskBeamCursorBitmap.fnv1aOffset
        expect(DeskBeamCursorBitmap.hex64(fnv) == "cbf29ce484222325", "FNV-1a 64 of nothing")
        fnv = DeskBeamCursorBitmap.fnv1a(fnv, UInt8(ascii: "a"))
        expect(DeskBeamCursorBitmap.hex64(fnv) == "af63dc4c8601ec8c", "FNV-1a 64 of \"a\"")
        expect(DeskBeamCursorBitmap.hex64(0xAB) == "00000000000000ab", "hash keeps leading zeros")
        let cursorHash = DeskBeamCursorBitmap.hash(width: 2, height: 1, hotX: 0, hotY: 0, rgba: [1, 2, 3, 4, 5, 6, 7, 8])
        expect(cursorHash.count == 16 && cursorHash.allSatisfy(\.isHexDigit) && cursorHash == cursorHash.lowercased(), "cursor hash is 16 lowercase hex")
        expect(cursorHash != DeskBeamCursorBitmap.hash(width: 2, height: 1, hotX: 1, hotY: 0, rgba: [1, 2, 3, 4, 5, 6, 7, 8]), "hotspot changes the hash")
        expect(cursorHash != DeskBeamCursorBitmap.hash(width: 1, height: 2, hotX: 0, hotY: 0, rgba: [1, 2, 3, 4, 5, 6, 7, 8]), "shape changes the hash")
        var pixels: [UInt8] = [128, 64, 0, 128, 10, 20, 30, 0, 255, 255, 255, 255, 50, 0, 0, 100]
        DeskBeamCursorBitmap.unpremultiply(&pixels)
        expect(pixels == [255, 128, 0, 128, 0, 0, 0, 0, 255, 255, 255, 255, 128, 0, 0, 100], "premultiplied to straight RGBA")
        let arrow = DeskBeamCursorBitmap.layout(width: 17, height: 23, hotX: 4, hotY: 4)
        expect(arrow.map { [$0.width, $0.height, $0.hotX, $0.hotY] } == [34, 46, 8, 8], "small cursor drawn at 2x")
        let big = DeskBeamCursorBitmap.layout(width: 128, height: 64, hotX: 200, hotY: -3)
        expect(big.map { [$0.width, $0.height, $0.hotX, $0.hotY] } == [64, 32, 63, 0], "large cursor capped at 64, hotspot clamped")
        expect(DeskBeamCursorBitmap.layout(width: 0, height: 10, hotX: 0, hotY: 0) == nil, "empty cursor has no bitmap")

        var ltr = DeskBeamLTRTracker()
        ltr.record(token: 1, seq: 10)
        ltr.record(token: 2, seq: 20)
        expect(ltr.beginRecovery() == nil, "no ack yet: recovery needs an IDR")
        ltr.reset()
        ltr.record(token: 1, seq: 10)
        ltr.record(token: 2, seq: 20)
        ltr.acknowledge(seq: 15)
        expect(ltr.acknowledged == [1] && ltr.pending.map(\.token) == [2] && ltr.lastAcknowledgedSeq == 15, "ack covers only LTRs at or before its seq")
        expect(ltr.takeUnreported() == [1] && ltr.takeUnreported().isEmpty, "acked tokens reported to the encoder once")
        ltr.acknowledge(seq: 12)
        expect(ltr.lastAcknowledgedSeq == 15, "older ack ignored")
        expect(ltr.beginRecovery() == [1] && ltr.pending.isEmpty, "recovery refreshes from the acked LTR, forgets unacked ones")
        ltr.record(token: 3, seq: 30)
        ltr.acknowledge(seq: 40)
        expect(ltr.acknowledged == [1], "LTRs coming out before the refresh may have been dropped: not counted")
        ltr.recoveryEmitted()
        ltr.record(token: 4, seq: 50)
        ltr.acknowledge(seq: 50)
        expect(ltr.acknowledged == [1, 4], "after the refresh LTRs count again")
        ltr.reset()
        expect(ltr.acknowledged.isEmpty && ltr.lastAcknowledgedSeq == nil, "IDR forgets every LTR")
        for i in 0..<20 { ltr.record(token: i, seq: UInt32(i)) }
        ltr.acknowledge(seq: 12)
        expect(ltr.acknowledged == [12] && ltr.pending.map(\.token) == Array(13..<20), "an ack takes the newest LTR it covers")
        for i in 0..<300 { ltr.record(token: 100 + i, seq: UInt32(100 + i)) }
        expect(ltr.pending.count == DeskBeamLTRTracker.maxPending && ltr.pending.last?.token == 399, "pending LTRs stay bounded")
        for i in 0..<20 { ltr.acknowledge(seq: UInt32(150 + i)) }
        expect(ltr.acknowledged.count == DeskBeamLTRTracker.maxTokens && ltr.acknowledged.last == 169, "acknowledged LTRs stay bounded")

        if failed > 0 {
            FileHandle.standardError.write(Data("\(failed) checks failed\n".utf8))
            exit(1)
        }
        print("CyclopLogicCheck: ok")
    }
}
