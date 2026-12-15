import Foundation

/// Pure virtual-clock scheduler for background subscription refreshes in `vpnguard-netwatch`.
public struct SubscriptionRefreshCandidate: Equatable, Sendable {
    public let id: String
    public let updatedAt: Int64
    public let updateIntervalHours: Int

    public init(id: String, updatedAt: Int64, updateIntervalHours: Int) {
        self.id = id
        self.updatedAt = updatedAt
        self.updateIntervalHours = updateIntervalHours
    }
}

public struct SubscriptionRefreshMonitor: Sendable {
    public static let pollIntervalSec: TimeInterval = 30 * 60
    public static let failureBackoffSec: TimeInterval = 60 * 60

    private var failedAt: [String: TimeInterval] = [:]

    public init() {}

    /// Returns subscription IDs that are due for background refresh at `now` (Unix epoch seconds).
    /// Skips all refreshes during captive pause, wake grace, or when protection is off and offline.
    public func dueSubscriptionIds(
        candidates: [SubscriptionRefreshCandidate],
        now: TimeInterval,
        captivePauseActive: Bool,
        inWakeGrace: Bool,
        desiredOn: Bool,
        hasNetwork: Bool
    ) -> [String] {
        guard !captivePauseActive, !inWakeGrace else { return [] }
        if !desiredOn && !hasNetwork { return [] }

        var due: [String] = []
        for sub in candidates {
            if let lastFail = failedAt[sub.id], (now - lastFail) < Self.failureBackoffSec {
                continue
            }
            let intervalSec = TimeInterval(max(1, sub.updateIntervalHours)) * 3600.0
            if sub.updatedAt <= 0 || (now - TimeInterval(sub.updatedAt)) >= intervalSec {
                due.append(sub.id)
            }
        }
        return due
    }

    public mutating func recordResult(id: String, succeeded: Bool, now: TimeInterval) {
        if succeeded {
            failedAt.removeValue(forKey: id)
        } else {
            failedAt[id] = now
        }
    }
}
