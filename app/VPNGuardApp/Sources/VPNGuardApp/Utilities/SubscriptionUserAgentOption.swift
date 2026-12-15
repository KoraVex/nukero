import Foundation
import VPNGuardSchema

/// Picker presentation for the closed `SubscriptionUserAgent` list (ADR 0005).
extension SubscriptionUserAgent {
    var title: String {
        switch self {
        case .vpnguard: return L("VPNGuard (по умолчанию)")
        case .v2rayng: return "v2rayNG"
        case .v2rayn: return "v2rayN"
        }
    }

    /// Short explanation shown under the picker: shown only for a non-default choice, since the
    /// default needs none.
    var hint: String? {
        self == .default ? nil : L("Часть панелей отдаёт серверы только известным клиентам. Выбирайте, если импорт вернул страницу или ошибку формата.")
    }
}

enum SubscriptionUserAgentBadge {
    /// Title for a subscription card badge; nil for the default or an unreadable stored value.
    static func title(forStored id: String) -> String? {
        guard let value = try? SubscriptionUserAgent.parse(id), value != .default else { return nil }
        return value.title
    }
}
