import Foundation

/// The grouped quota summary used by Antigravity's Model Quota panel.
///
/// The local language server wraps it in `{"response": …}`; Google's
/// `retrieveUserQuotaSummary` returns the groups at the top level. Both decode.
public struct AntigravityQuota: Codable, Sendable {
    public struct Group: Codable, Sendable {
        public let displayName: String
        private let buckets: [Window]
        /// When this group last came from a live source. Set by `merged`,
        /// absent in server responses.
        public private(set) var updatedAt: Date?

        public var windows: [Window] {
            [Window.Period.fiveHours, .weekly].compactMap { period in
                buckets.first { $0.period == period && $0.usedPercent != nil }
            }
        }

        fileprivate func stamped(_ date: Date) -> Group {
            var copy = self
            copy.updatedAt = date
            return copy
        }
    }

    public struct Window: Codable, Sendable {
        public enum Period: String, Sendable {
            case fiveHours = "5h"
            case weekly
        }

        private let window: String
        private let remainingFraction: Double?
        private let resetTime: String?

        public var period: Period? { Period(rawValue: window) }

        public var usedPercent: Double? {
            guard let remainingFraction, (0...1).contains(remainingFraction) else { return nil }
            return (1 - remainingFraction) * 100
        }

        /// A remembered window whose reset already passed is fresh again.
        public func usedPercent(at now: Date) -> Double? {
            if let resetsAt, resetsAt <= now { return 0 }
            return usedPercent
        }

        public var resetsAt: Date? { resetTime.flatMap(LimitResetSummary.parseISO8601) }
    }

    private var allGroups: [Group]

    public var groups: [Group] { allGroups.filter { !$0.windows.isEmpty } }

    private enum CodingKeys: String, CodingKey { case response, groups }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let body = container.contains(.response)
            ? try container.nestedContainer(keyedBy: CodingKeys.self, forKey: .response)
            : container
        allGroups = try body.decode([Group].self, forKey: .groups)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(groups, forKey: .groups)
    }

    private init(groups: [Group]) { allGroups = groups }

    /// Stamps this live response with `now` and keeps remembered groups it
    /// left out — Google's endpoint can omit a whole group that the app shows.
    /// Remembered groups older than a week carry nothing a reset hasn't erased.
    public func merged(over cached: AntigravityQuota?, at now: Date) -> AntigravityQuota {
        let fresh = groups.map { $0.stamped(now) }
        let freshNames = Set(fresh.map(\.displayName))
        let kept = (cached?.groups ?? []).filter {
            !freshNames.contains($0.displayName) &&
                ($0.updatedAt.map { now.timeIntervalSince($0) < 8 * 86_400 } ?? false)
        }
        let order = (cached?.groups ?? []).map(\.displayName)
        let all = fresh + kept
        return AntigravityQuota(groups: all.sorted { a, b in
            (order.firstIndex(of: a.displayName) ?? .max) < (order.firstIndex(of: b.displayName) ?? .max)
        })
    }
}
