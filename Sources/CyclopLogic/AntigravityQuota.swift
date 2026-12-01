import Foundation

/// The grouped quota summary used by Antigravity's Model Quota panel.
public struct AntigravityQuota: Decodable, Sendable {
    public struct Group: Decodable, Sendable {
        public let displayName: String
        private let buckets: [Window]

        public var windows: [Window] {
            [Window.Period.fiveHours, .weekly].compactMap { period in
                buckets.first { $0.period == period && $0.usedPercent != nil }
            }
        }
    }

    public struct Window: Decodable, Sendable {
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

        public var resetsAt: Date? { resetTime.flatMap(LimitResetSummary.parseISO8601) }
    }

    private struct Response: Decodable {
        let groups: [Group]
    }

    private let response: Response

    public var groups: [Group] { response.groups.filter { !$0.windows.isEmpty } }
}
