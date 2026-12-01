import Foundation

struct GeminiUsageReport: Codable {
    enum Status: String, Codable {
        case ready, signedOut, unavailable
    }

    struct Window: Codable {
        let usedPercent: Double
        let resetEpochSeconds: Double?

        var isValid: Bool {
            (0...100).contains(usedPercent) && (resetEpochSeconds?.isFinite ?? true)
        }

        func upcomingReset(after now: Date) -> Date? {
            guard let resetEpochSeconds else { return nil }
            let date = Date(timeIntervalSince1970: resetEpochSeconds)
            return date > now ? date : nil
        }
    }

    let status: Status
    let fiveHour: Window?
    let weekly: Window?

    var isValid: Bool {
        let windows = [fiveHour, weekly].compactMap { $0 }
        return status == .ready ? !windows.isEmpty && windows.allSatisfy(\.isValid) : windows.isEmpty
    }
}

struct GeminiUsageSnapshot: Codable {
    let report: GeminiUsageReport
    let syncedAt: Date
}

@MainActor
final class GeminiUsageStore: ObservableObject {
    @Published private(set) var snapshot: GeminiUsageSnapshot?

    func reload() {
        snapshot = GeminiUsageBridge.load()
    }
}
