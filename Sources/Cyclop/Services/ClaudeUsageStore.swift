import CyclopLogic
import Foundation

/// One rolling limit window — Claude Code tracks a five-hour and a seven-day
/// one side by side.
struct ClaudeUsageWindow: Decodable {
    let utilization: Double?
    let resetsAt: Date?
}

/// Pay-as-you-go credits spent once the plan's own windows run out. Absent on
/// plans that never turned it on, which is why every field here is optional.
struct ClaudeExtraUsage: Decodable {
    let isEnabled: Bool
    let utilization: Double?
    let currency: String?
    /// `used_credits` / `monthly_limit` arrive as minor units — cents, not
    /// euros — same idea as Stripe's `amount_minor`. Divided through once
    /// here so nothing downstream has to remember the scale.
    private let usedCredits: Double?
    private let monthlyLimit: Double?
    private let decimalPlaces: Int?

    var used: Double? { usedCredits.map { $0 / scale } }
    var limit: Double? { monthlyLimit.map { $0 / scale } }
    private var scale: Double { pow(10, Double(decimalPlaces ?? 2)) }
}

/// Banked usage-limit reset grant returned inside `cedar_ember.grants`.
struct ClaudeResetGrant: Decodable {
    let label: String?
    let resetsLeft: Int?
    let endsAt: Date?
    let clears: [String]?
    let paused: Bool?
}

struct ClaudeCedarEmber: Decodable {
    let eligible: Bool?
    let grants: [ClaudeResetGrant]?
}

struct ClaudeUsageSnapshot: Decodable {
    let fiveHour: ClaudeUsageWindow
    let sevenDay: ClaudeUsageWindow
    let extraUsage: ClaudeExtraUsage?
    let cedarEmber: ClaudeCedarEmber?

    private enum CodingKeys: String, CodingKey {
        case fiveHour, sevenDay, extraUsage, cedarEmber
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        fiveHour = try container.decode(ClaudeUsageWindow.self, forKey: .fiveHour)
        sevenDay = try container.decode(ClaudeUsageWindow.self, forKey: .sevenDay)
        extraUsage = try? container.decodeIfPresent(ClaudeExtraUsage.self, forKey: .extraUsage)
        // Optional & fault-tolerant: a future schema change in `cedar_ember`
        // must never break the core 5-hour / 7-day usage bars.
        cedarEmber = try? container.decodeIfPresent(ClaudeCedarEmber.self, forKey: .cedarEmber)
    }

    func limitResets(now: Date = .now) -> LimitResetSummary? {
        guard let cedarEmber, cedarEmber.eligible != false, let rawGrants = cedarEmber.grants else {
            return nil
        }
        let grants = rawGrants.compactMap { grant -> LimitResetGrant? in
            guard grant.paused != true, let left = grant.resetsLeft, left > 0 else { return nil }
            let scope = LimitResetSummary.scopeForClaude(clears: grant.clears ?? [], label: grant.label)
            return LimitResetGrant(scope: scope, count: left, expiresAt: grant.endsAt)
        }
        return LimitResetSummary.build(grants: grants, now: now)
    }
}

/// Claude's own numbers, fetched the same way the Claude Code CLI's status
/// line does: the OAuth token it already stored at login — Keychain first,
/// its credentials file as a fallback — sent to the account's own usage
/// endpoint. No login of Cyclop's own, no third-party plugin to depend on;
/// the token is one Claude Code already put on this Mac.
///
/// Re-fetched on every visit to the tab, like `SnippetStore.reload()` re-reads
/// its file — except the source here is a live endpoint, not a file, so a
/// short-lived cache guards against a network round trip on every hover.
@MainActor
final class ClaudeUsageStore: ObservableObject {
    @Published private(set) var snapshot: ClaudeUsageSnapshot?
    /// True once a fetch has been tried and found no token at all — signed
    /// out is a different message than "Claude did not answer".
    @Published private(set) var noCredentials = false
    /// True once a fetch has been tried and failed while a token was found —
    /// offline, or Claude's endpoint is unhappy.
    @Published private(set) var unreachable = false

    private var lastFetch: Date?
    /// Long enough that switching tabs back and forth does not hammer the
    /// endpoint; short enough that a number just spent shows up promptly.
    private static let minRefetchInterval: TimeInterval = 20

    func reload(force: Bool = false) {
        if !force, let lastFetch, Date().timeIntervalSince(lastFetch) < Self.minRefetchInterval { return }
        lastFetch = Date()
        Task { await fetch() }
    }

    private func fetch() async {
        guard let token = await Self.token() else {
            noCredentials = true
            unreachable = false
            return
        }
        var (fresh, status) = await Self.fetchLive(token: token)
        // Only a rejected token is worth another look — going offline must
        // not throw the cache away and send the next visit to Keychain. A
        // token Claude Code has since rotated comes back 429, not 401.
        if fresh == nil, status == 401 || status == 403 || status == 429 {
            UsageTokenCache.clearClaude()
            if let retry = await Self.token(), retry != token {
                (fresh, _) = await Self.fetchLive(token: retry)
            }
        }
        if let fresh {
            snapshot = fresh
            noCredentials = false
            unreachable = false
            return
        }
        unreachable = true
        noCredentials = false
    }

    /// Off the main thread: a first-time Keychain dialog must not freeze the UI.
    private static func token() async -> String? {
        await Task.detached(priority: .utility) { readToken() }.value
    }

    /// Claude Code's file first, then Cyclop's own cache, then Keychain —
    /// which, read through `security`, does not ask for a password.
    private nonisolated static func readToken() -> String? {
        let file = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".claude/.credentials.json")
        if let data = try? Data(contentsOf: file), let token = extractAccessToken(data) {
            UsageTokenCache.storeClaude(token)
            return token
        }
        if let cached = UsageTokenCache.claude { return cached }
        if let data = UsageTokenCache.keychain(service: "Claude Code-credentials"),
           let token = extractAccessToken(data) {
            UsageTokenCache.storeClaude(token)
            return token
        }
        return nil
    }

    private nonisolated static func extractAccessToken(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let oauth = json["claudeAiOauth"] as? [String: Any], let token = oauth["accessToken"] as? String {
            return token
        }
        return json["accessToken"] as? String
    }

    /// Matches Claude Code's own CLI identity so `?cedar_ember=1` returns
    /// banked limit-reset grants instead of rejecting the surface.
    private static let cliUserAgent: String = {
        let fallback = "2.1.332"
        let versionsDir = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: ".local/share/claude/versions")
        var best = fallback
        if let entries = try? FileManager.default.contentsOfDirectory(atPath: versionsDir.path) {
            for name in entries where AppVersion.isNewer(name, than: best) {
                best = name
            }
        }
        return "claude-cli/\(best) (external, cli)"
    }()

    /// Same request the status line makes: zero LLM tokens spent, five
    /// seconds to answer or it is treated as unreachable.
    private static func fetchLive(token: String) async -> (ClaudeUsageSnapshot?, Int?) {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage?cedar_ember=1")!)
        request.timeoutInterval = 5
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(cliUserAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else { return (nil, nil) }
        guard http.statusCode == 200 else { return (nil, http.statusCode) }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = LimitResetSummary.parseISO8601(string) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Bad date: \(string)")
            }
            return date
        }
        return (try? decoder.decode(ClaudeUsageSnapshot.self, from: data), 200)
    }
}
