import Foundation
import NukeroSchema

/// How close a subscription is to its end date. Raw values order the severity.
public enum SubscriptionExpiryLevel: Int, Comparable, Codable, Sendable {
    case within7Days = 1
    case within3Days = 2
    case within1Day = 3
    case expired = 4

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// How much of the traffic quota is used. Raw values order the severity.
public enum SubscriptionTrafficLevel: Int, Comparable, Codable, Sendable {
    case used80 = 1
    case used95 = 2
    case exhausted = 3

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Warnings a subscription currently deserves. Pure value: no UI, no side effects.
public struct SubscriptionAlertState: Equatable, Sendable {
    public var expiry: SubscriptionExpiryLevel?
    public var traffic: SubscriptionTrafficLevel?
    /// Whole days left, rounded up (`nil` when the subscription never expires or has expired).
    public var daysLeft: Int?
    /// Share of the quota still available, in whole percent rounded up (`nil` when unlimited).
    public var remainingPercent: Int?

    public var isEmpty: Bool { expiry == nil && traffic == nil }
    /// Red instead of orange: expired, under a day left, or no traffic left.
    public var isCritical: Bool {
        if let expiry, expiry >= .within1Day { return true }
        return traffic == .exhausted
    }
}

public enum SubscriptionAlertEvaluator {
    static let day: Int64 = 86_400

    /// `total == 0`/missing means unlimited traffic, `expire == 0`/missing means no end date:
    /// neither produces a warning.
    public static func evaluate(_ info: SubscriptionUserInfo?, now: Date) -> SubscriptionAlertState {
        var state = SubscriptionAlertState()
        guard let info else { return state }

        if let expire = info.expire, expire > 0 {
            let remaining = expire - Int64(now.timeIntervalSince1970.rounded(.down))
            if remaining <= 0 {
                state.expiry = .expired
            } else {
                state.daysLeft = Int((remaining + day - 1) / day)
                if remaining <= day {
                    state.expiry = .within1Day
                } else if remaining <= 3 * day {
                    state.expiry = .within3Days
                } else if remaining <= 7 * day {
                    state.expiry = .within7Days
                }
            }
        }

        if let total = info.total, total > 0 {
            let usedPercent = Int(min(100, (Double(info.usedBytes) * 100 / Double(total)).rounded(.down)))
            state.remainingPercent = 100 - usedPercent
            if usedPercent >= 100 {
                state.traffic = .exhausted
            } else if usedPercent >= 95 {
                state.traffic = .used95
            } else if usedPercent >= 80 {
                state.traffic = .used80
            }
        }
        return state
    }
}

// MARK: - Notification ledger

/// What was already announced for one subscription, plus the parameters the levels were counted for.
public struct SubscriptionAlertRecord: Codable, Equatable, Sendable {
    var expire: Int64
    var total: Int64
    var expiryLevel: Int
    var trafficLevel: Int
}

public enum SubscriptionAlertKind: Equatable, Sendable {
    case expiry(SubscriptionExpiryLevel)
    case traffic(SubscriptionTrafficLevel)
}

/// Decides which alerts are news. Pure: the caller stores the returned record.
public enum SubscriptionAlertLedger {
    /// A level is announced the first time it is reached. A renewal (`expire` or `total` changed) or a
    /// drop to a lower level (the quota was reset) re-arms the thresholds.
    public static func decide(
        previous: SubscriptionAlertRecord?,
        info: SubscriptionUserInfo?,
        now: Date
    ) -> (newAlerts: [SubscriptionAlertKind], record: SubscriptionAlertRecord) {
        let state = SubscriptionAlertEvaluator.evaluate(info, now: now)
        let expire = max(0, info?.expire ?? 0)
        let total = max(0, info?.total ?? 0)

        var notifiedExpiry = previous?.expiryLevel ?? 0
        var notifiedTraffic = previous?.trafficLevel ?? 0
        if let previous {
            if previous.expire != expire { notifiedExpiry = 0 }
            if previous.total != total { notifiedTraffic = 0 }
        }

        let expiryNow = state.expiry?.rawValue ?? 0
        let trafficNow = state.traffic?.rawValue ?? 0
        var alerts: [SubscriptionAlertKind] = []
        if expiryNow > notifiedExpiry, let level = state.expiry { alerts.append(.expiry(level)) }
        if trafficNow > notifiedTraffic, let level = state.traffic { alerts.append(.traffic(level)) }

        // The record always mirrors the current levels: a lower level (quota reset) re-arms the next rise.
        let record = SubscriptionAlertRecord(expire: expire, total: total, expiryLevel: expiryNow, trafficLevel: trafficNow)
        return (alerts, record)
    }
}

// MARK: - Text

public enum SubscriptionAlertText {
    /// Short sentence for a card, banner or notification.
    public static func message(for state: SubscriptionAlertState) -> [String] {
        var lines: [String] = []
        if let expiry = state.expiry { lines.append(message(forExpiry: expiry, daysLeft: state.daysLeft)) }
        if let traffic = state.traffic { lines.append(message(forTraffic: traffic, remainingPercent: state.remainingPercent)) }
        return lines
    }

    public static func message(forExpiry level: SubscriptionExpiryLevel, daysLeft: Int?) -> String {
        if level == .expired { return L("Подписка истекла") }
        guard let days = daysLeft, days > 1 else { return L("Истекает менее чем через сутки") }
        let number = "\(days)"
        switch PluralForm.of(days, language: L10n.languageCode) {
        case .one: return L("Истекает через %@ день", number)
        case .few: return L("Истекает через %@ дня", number)
        case .many: return L("Истекает через %@ дней", number)
        }
    }

    public static func message(forTraffic level: SubscriptionTrafficLevel, remainingPercent: Int?) -> String {
        if level == .exhausted { return L("Трафик исчерпан") }
        return L("Осталось %@ трафика", "\(remainingPercent ?? 0)%")
    }

    public static func message(for kind: SubscriptionAlertKind, state: SubscriptionAlertState) -> String {
        switch kind {
        case .expiry(let level): return message(forExpiry: level, daysLeft: state.daysLeft)
        case .traffic(let level): return message(forTraffic: level, remainingPercent: state.remainingPercent)
        }
    }
}

/// Plural category for the shipped languages (Russian has three forms; English and Chinese use
/// `one` for 1 only / always `many` with identical texts).
public enum PluralForm: Sendable {
    case one, few, many

    public static func of(_ n: Int, language: String) -> PluralForm {
        switch language {
        case "ru":
            let mod10 = n % 10, mod100 = n % 100
            if mod10 == 1 && mod100 != 11 { return .one }
            if (2...4).contains(mod10) && !(12...14).contains(mod100) { return .few }
            return .many
        case "en":
            return n == 1 ? .one : .many
        default:
            return .many
        }
    }
}

// MARK: - Notifier

/// Sends a system notification when a subscription first reaches a new threshold.
/// State lives in `UserDefaults`; the transport is injected.
public final class SubscriptionAlertNotifier {
    public static let enabledKey = "warnAboutSubscriptionExpiry"
    static let ledgerKey = "subscriptionAlertLedger"

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// On by default.
    public static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Returns the notifications sent as `(title, message)`. Does nothing, and keeps the ledger,
    /// while the setting is off, so turning it on announces what is still true.
    @discardableResult
    public func process(
        subscriptions: [SubscriptionInfo],
        now: Date = Date(),
        send: (_ title: String, _ message: String) -> Void
    ) -> [(title: String, message: String)] {
        guard Self.isEnabled(defaults) else { return [] }
        var ledger = loadLedger()
        var sent: [(title: String, message: String)] = []
        var next: [String: SubscriptionAlertRecord] = [:]

        for sub in subscriptions {
            let result = SubscriptionAlertLedger.decide(previous: ledger[sub.id], info: sub.userInfo, now: now)
            next[sub.id] = result.record
            let state = SubscriptionAlertEvaluator.evaluate(sub.userInfo, now: now)
            for kind in result.newAlerts {
                let text = SubscriptionAlertText.message(for: kind, state: state)
                let name = sub.name.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                let label = name.count > 40 ? String(name.prefix(39)) + "…" : name
                sent.append((text, label.isEmpty ? L("Подписка") : L("Подписка «%@»", label)))
            }
        }
        ledger = next // forgets deleted subscriptions
        saveLedger(ledger)
        for item in sent { send(item.title, item.message) }
        return sent
    }

    private func loadLedger() -> [String: SubscriptionAlertRecord] {
        guard let data = defaults.data(forKey: Self.ledgerKey),
              let decoded = try? JSONDecoder().decode([String: SubscriptionAlertRecord].self, from: data) else { return [:] }
        return decoded
    }

    private func saveLedger(_ ledger: [String: SubscriptionAlertRecord]) {
        if let data = try? JSONEncoder().encode(ledger) { defaults.set(data, forKey: Self.ledgerKey) }
    }
}
