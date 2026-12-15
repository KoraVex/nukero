import Foundation
import NukeroSchema

extension AuditTestItem {
    /// Known backend detail texts are shown in the user's language; everything else stays as the CLI wrote it.
    public var localizedDetails: String {
        switch detailsKey {
        case "ipv6-unavailable":
            return L("В этой сети нет IPv6: утечка по IPv6 сейчас невозможна, блокировка PF не проверена")
        default:
            return details
        }
    }
}
