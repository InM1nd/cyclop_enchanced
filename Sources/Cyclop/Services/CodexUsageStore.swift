import CyclopLogic
import Foundation

/// The account's live windows come from ChatGPT's `wham/usage`, the same
/// endpoint Codex's `/status` asks. When it cannot be reached, the CLI's own
/// local session log is the fallback: the number the Codex TUI would show as
/// of the last turn run on this Mac.
struct CodexUsageWindow: Decodable {
    let usedPercent: Double?
    let windowMinutes: Int?
    let resetsAt: Int?

    var resetDate: Date? { resetsAt.map { Date(timeIntervalSince1970: TimeInterval($0)) } }

    /// The log only updates on a Codex turn, so a window that has reset since
    /// still carries its old percentage — a reset in the past means 0% used.
    var isExpired: Bool { resetDate.map { $0 <= Date() } ?? false }
    var currentPercent: Double? { isExpired ? 0 : usedPercent }
    var currentResetDate: Date? { isExpired ? nil : resetDate }
}

struct CodexCredits: Decodable {
    let hasCredits: Bool
    let balance: String?
}

struct CodexRateLimits: Decodable {
    let primary: CodexUsageWindow?
    let secondary: CodexUsageWindow?
    let credits: CodexCredits?
}

private struct CodexEventLine: Decodable {
    let timestamp: String?
    let payload: Payload
    struct Payload: Decodable {
        let rateLimits: CodexRateLimits?
    }
}

private struct CodexAuthFile: Decodable {
    struct Tokens: Decodable {
        let accessToken: String?
        let accountId: String?
    }
    let tokens: Tokens?
}

/// `wham/usage`: account-wide, so it stays current while Codex runs on
/// another machine and this Mac's session logs go quiet.
private struct CodexLiveUsage: Decodable {
    struct Window: Decodable {
        let usedPercent: Double?
        let limitWindowSeconds: Int?
        let resetAt: Int?

        var window: CodexUsageWindow {
            CodexUsageWindow(usedPercent: usedPercent, windowMinutes: limitWindowSeconds.map { $0 / 60 }, resetsAt: resetAt)
        }
    }
    struct RateLimit: Decodable {
        let primaryWindow: Window?
        let secondaryWindow: Window?
    }
    let rateLimit: RateLimit?
    let credits: CodexCredits?
}

private struct CodexResetCredit: Decodable {
    let status: String?
    let title: String?
    let expiresAt: Date?
}

private struct CodexResetCreditsResponse: Decodable {
    let availableCount: Int?
    let credits: [CodexResetCredit]?
}

private enum CodexResetFetchOutcome {
    case loaded(LimitResetSummary?)
    case noCredentials
    case failure
}

/// Reads the newest `~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl` file for
/// its last `rate_limits` snapshot — no token, no network, just the log the
/// Codex CLI already writes after every turn. Banked limit-reset credits live
/// only on ChatGPT's backend, so they are fetched separately with the token
/// Codex CLI already stored in `~/.codex/auth.json`.
@MainActor
final class CodexUsageStore: ObservableObject {
    @Published private(set) var snapshot: CodexRateLimits?
    /// When the snapshot's own event happened — the only honest freshness
    /// this can offer, since it is only ever as current as Codex's last turn.
    @Published private(set) var asOf: Date?
    /// Banked rate-limit reset credits available on the signed-in Codex account.
    @Published private(set) var limitResets: LimitResetSummary?

    private var lastFetch: Date?
    /// Long enough that switching tabs back and forth does not re-read
    /// session logs continuously; short enough that fresh quota updates appear.
    private static let minRefetchInterval: TimeInterval = 20

    private static nonisolated let root = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".codex/sessions")
    private static nonisolated let authURL = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: ".codex/auth.json")

    func reload(force: Bool = false) {
        if !force, let lastFetch, Date().timeIntervalSince(lastFetch) < Self.minRefetchInterval { return }
        lastFetch = Date()
        Task {
            async let liveResult = Self.fetchLive()
            async let resetOutcome = Self.fetchLimitResets()

            if let live = await liveResult {
                self.snapshot = live
                self.asOf = Date()
            } else {
                let result = await Self.loadLatest()
                self.snapshot = result?.snapshot
                self.asOf = result?.asOf
            }

            switch await resetOutcome {
            case .loaded(let summary):
                self.limitResets = summary
            case .noCredentials:
                self.limitResets = nil
            case .failure:
                // Offline or expired token: keep the last known resets rather
                // than flashing the badge away on a transient error.
                break
            }
        }
    }

    private static nonisolated func readAuth() -> (accessToken: String, accountId: String?)? {
        guard let data = try? Data(contentsOf: authURL) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let auth = try? decoder.decode(CodexAuthFile.self, from: data),
              let token = auth.tokens?.accessToken, !token.isEmpty else { return nil }
        return (token, auth.tokens?.accountId)
    }

    private static nonisolated func request(_ path: String, auth: (accessToken: String, accountId: String?)) -> URLRequest {
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/\(path)")!)
        request.timeoutInterval = 5
        request.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("codex-cli", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let accountId = auth.accountId, !accountId.isEmpty {
            request.setValue(accountId, forHTTPHeaderField: "ChatGPT-Account-Id")
        }
        return request
    }

    /// Nil on any failure, so the local session log can stand in.
    private static nonisolated func fetchLive() async -> CodexRateLimits? {
        guard let auth = readAuth(),
              let (data, response) = try? await URLSession.shared.data(for: request("usage", auth: auth)),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let usage = try? decoder.decode(CodexLiveUsage.self, from: data),
              let limits = usage.rateLimit,
              limits.primaryWindow != nil || limits.secondaryWindow != nil else { return nil }
        return CodexRateLimits(primary: limits.primaryWindow?.window, secondary: limits.secondaryWindow?.window, credits: usage.credits)
    }

    private static nonisolated func fetchLimitResets() async -> CodexResetFetchOutcome {
        guard let auth = readAuth() else { return .noCredentials }
        guard let (data, response) = try? await URLSession.shared.data(for: request("rate-limit-reset-credits", auth: auth)),
              let http = response as? HTTPURLResponse else { return .failure }
        if http.statusCode == 401 || http.statusCode == 403 { return .noCredentials }
        guard http.statusCode == 200 else { return .failure }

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
        guard let parsed = try? decoder.decode(CodexResetCreditsResponse.self, from: data) else {
            return .failure
        }
        let grants = (parsed.credits ?? []).compactMap { credit -> LimitResetGrant? in
            if let status = credit.status, status.lowercased() != "available" { return nil }
            return LimitResetGrant(
                scope: LimitResetSummary.scopeForCodex(title: credit.title),
                count: 1,
                expiresAt: credit.expiresAt
            )
        }
        return .loaded(LimitResetSummary.build(grants: grants, reportedAvailableCount: parsed.availableCount))
    }

    private static nonisolated func loadLatest() async -> (snapshot: CodexRateLimits, asOf: Date?)? {
        await Task.detached(priority: .utility) {
            // ponytail: newest three files — a session that just started has no
            // snapshot yet, the one before it usually does.
            for file in latestRolloutFiles().prefix(3) {
                if let found = readLatestRateLimits(from: file) { return found }
            }
            return nil
        }.value
    }

    /// Reads from the end of the file in expanding windows so even gigabyte-sized
    /// session logs don't exhaust memory or block execution.
    private static nonisolated func readLatestRateLimits(from url: URL) -> (snapshot: CodexRateLimits, asOf: Date?)? {
        guard let fileHandle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fileHandle.close() }

        guard let fileSize = try? fileHandle.seekToEnd(), fileSize > 0 else { return nil }

        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase

        // Try reading expanding windows from the end of the file: 256 KB, 1 MB, 4 MB, up to 32 MB
        var windowSize: UInt64 = 256 * 1024
        let maxWindow: UInt64 = min(fileSize, 32 * 1024 * 1024)

        while true {
            let currentReadSize = min(fileSize, windowSize)
            let offset = fileSize - currentReadSize
            do {
                try fileHandle.seek(toOffset: offset)
                let data = fileHandle.readData(ofLength: Int(currentReadSize))
                if let parsed = parseRateLimits(from: data, isStartOfFile: offset == 0, decoder: decoder) {
                    return parsed
                }
            } catch {
                return nil
            }

            if currentReadSize >= maxWindow { break }
            windowSize = min(windowSize * 4, maxWindow)
        }
        return nil
    }

    private static nonisolated func parseRateLimits(from data: Data, isStartOfFile: Bool, decoder: JSONDecoder) -> (snapshot: CodexRateLimits, asOf: Date?)? {
        let text = String(decoding: data, as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        // If we didn't start at offset 0, the first line is likely partial; drop it.
        if !isStartOfFile && !lines.isEmpty {
            lines.removeFirst()
        }
        for line in lines.reversed() {
            guard line.contains("\"rate_limits\":{") else { continue }
            guard let event = try? decoder.decode(CodexEventLine.self, from: Data(line.utf8)),
                  let rateLimits = event.payload.rateLimits,
                  // Other buckets (`limit_id: "premium"`) carry null windows;
                  // they would blank the card if taken as the latest.
                  rateLimits.primary != nil || rateLimits.secondary != nil else { continue }
            let asOf = event.timestamp.flatMap(Self.parseTimestamp)
            return (rateLimits, asOf)
        }
        return nil
    }

    private static nonisolated func parseTimestamp(_ string: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: string)
    }

    /// Newest by modification time, not by the date in the path. A long-lived
    /// Codex session keeps appending to the folder it was born in — lexical
    /// "latest day" then points at a quieter newer folder and freezes Usage.
    private static nonisolated func latestRolloutFiles() -> [URL] {
        guard let enumerator = FileManager.default.enumerator(
            at: root,
            includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var files: [(url: URL, date: Date)] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "jsonl",
                  url.lastPathComponent.hasPrefix("rollout-") else { continue }
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey]),
                  values.isRegularFile == true,
                  let date = values.contentModificationDate else { continue }
            files.append((url, date))
        }
        return files.sorted { $0.date > $1.date }.map(\.url)
    }
}
