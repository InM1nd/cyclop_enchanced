import Foundation

/// One banked rate-limit reset grant (from Claude's `cedar_ember` or Codex's
/// `rate-limit-reset-credits`), reduced to the scope, count and expiry date the
/// Usage card needs.
public struct LimitResetGrant: Equatable, Sendable {
    public enum Scope: Equatable, Sendable {
        /// Clears both the short (5-hour) and weekly windows.
        case full
        /// Clears only the 5-hour session window.
        case session
        /// Clears only the weekly window.
        case weekly
        /// Model-scoped or custom grant (e.g. "Fable").
        case named(String)
    }

    public let scope: Scope
    public let count: Int
    public let expiresAt: Date?

    public init(scope: Scope, count: Int, expiresAt: Date?) {
        self.scope = scope
        self.count = count
        self.expiresAt = expiresAt
    }
}

/// Active banked limit resets for a single usage provider.
public struct LimitResetSummary: Equatable, Sendable {
    public let grants: [LimitResetGrant]
    public let totalCount: Int

    public init(grants: [LimitResetGrant], totalCount: Int) {
        self.grants = grants
        self.totalCount = totalCount
    }

    public var earliestExpiry: Date? {
        grants.compactMap(\.expiresAt).min()
    }

    /// Drops grants that have expired since the summary was fetched so a
    /// long-open tab never displays stale counts or negative countdowns.
    public func active(at now: Date = Date()) -> LimitResetSummary? {
        if grants.isEmpty {
            return totalCount > 0 ? self : nil
        }
        return Self.build(grants: grants, now: now)
    }

    /// Count and earliest expiry of grants that will expire within `within`
    /// seconds from `now` (24 hours by default).
    public func expiringSoon(
        now: Date = Date(),
        within: TimeInterval = 24 * 3600
    ) -> (count: Int, earliest: Date)? {
        let cutoff = now.addingTimeInterval(within)
        let urgent = grants.filter { grant in
            guard let expiresAt = grant.expiresAt else { return false }
            return expiresAt > now && expiresAt <= cutoff
        }
        guard !urgent.isEmpty, let earliest = urgent.compactMap(\.expiresAt).min() else {
            return nil
        }
        let total = urgent.reduce(0) { $0 + $1.count }
        return total > 0 ? (total, earliest) : nil
    }

    /// Merges grants that share the same scope and expire on the same calendar
    /// day (e.g. two Fable resets expiring Mar 9 become one `×2` entry),
    /// preserving soonest-first order.
    public func groupedGrants(calendar: Calendar = .current) -> [LimitResetGrant] {
        var result: [LimitResetGrant] = []
        for grant in grants {
            if let index = result.firstIndex(where: { existing in
                existing.scope == grant.scope && Self.sameExpiryDay(existing.expiresAt, grant.expiresAt, calendar: calendar)
            }) {
                let existing = result[index]
                let earliest: Date?
                switch (existing.expiresAt, grant.expiresAt) {
                case let (lhs?, rhs?): earliest = min(lhs, rhs)
                case let (lhs?, nil): earliest = lhs
                case let (nil, rhs?): earliest = rhs
                case (nil, nil): earliest = nil
                }
                result[index] = LimitResetGrant(
                    scope: existing.scope,
                    count: existing.count + grant.count,
                    expiresAt: earliest
                )
            } else {
                result.append(grant)
            }
        }
        return result
    }

    private static func sameExpiryDay(_ lhs: Date?, _ rhs: Date?, calendar: Calendar) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case let (a?, b?): return calendar.isDate(a, inSameDayAs: b)
        default: return false
        }
    }

    /// Builds a clean summary from raw grants, dropping expired or zero-count
    /// entries and sorting soonest-expiring first. Returns `nil` when no resets
    /// are available.
    public static func build(
        grants: [LimitResetGrant],
        reportedAvailableCount: Int? = nil,
        now: Date = Date()
    ) -> LimitResetSummary? {
        let active = grants
            .filter { grant in
                guard grant.count > 0 else { return false }
                if let expiresAt = grant.expiresAt, expiresAt <= now { return false }
                return true
            }
            .sorted { lhs, rhs in
                switch (lhs.expiresAt, rhs.expiresAt) {
                case let (a?, b?): return a < b
                case (_?, nil): return true
                case (nil, _?): return false
                case (nil, nil): return false
                }
            }

        let grantSum = active.reduce(0) { $0 + $1.count }
        let total = max(grantSum, reportedAvailableCount ?? 0)
        guard total > 0 else { return nil }
        return LimitResetSummary(grants: active, totalCount: total)
    }

    /// Parses ISO-8601 timestamps both with and without fractional seconds.
    /// Claude's `/api/oauth/usage` mixes both formats in the same response.
    public static func parseISO8601(_ string: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: string) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: string)
    }

    /// Derives a concise scope from a Claude `cedar_ember` grant.
    public static func scopeForClaude(clears: [String], label: String?) -> LimitResetGrant.Scope {
        let set = Set(clears)
        if set.contains("five_hour") && set.contains("seven_day") {
            return .full
        }
        if let label, let named = extractClaudeNamedReset(from: label) {
            return .named(named)
        }
        if set.contains("five_hour") && set.contains("seven_day_overage_included") {
            return .full
        }
        if set.contains("seven_day") {
            return .weekly
        }
        if set.contains("five_hour") {
            return .session
        }
        if let trimmed = label?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty {
            return .named(trimmed)
        }
        return .full
    }

    /// Derives a concise scope from a Codex `rate-limit-reset-credits` item.
    public static func scopeForCodex(title: String?) -> LimitResetGrant.Scope {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let lower = trimmed.lowercased()
        if lower.contains("full") || (lower.contains("weekly") && (lower.contains("5 hr") || lower.contains("5-hour") || lower.contains("5h"))) {
            return .full
        }
        if lower.contains("weekly") || lower.contains("7-day") {
            return .weekly
        }
        if lower.contains("5 hr") || lower.contains("5-hour") || lower.contains("5h") || lower.contains("session") {
            return .session
        }
        if !trimmed.isEmpty {
            return .named(trimmed)
        }
        return .full
    }

    private static let genericClaudeWords: Set<String> = [
        "full", "limit", "usage-limit", "free", "extra", "session", "weekly", "rate-limit", "usage"
    ]

    private static func extractClaudeNamedReset(from label: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"\bone(?:\s+more)?\s+([A-Za-z0-9._-]+)\s+reset\b"#,
            options: [.caseInsensitive]
        ) else { return nil }
        let range = NSRange(label.startIndex..., in: label)
        guard let match = regex.firstMatch(in: label, range: range),
              let tokenRange = Range(match.range(at: 1), in: label) else {
            return nil
        }
        let candidate = String(label[tokenRange])
        return genericClaudeWords.contains(candidate.lowercased()) ? nil : candidate
    }
}
