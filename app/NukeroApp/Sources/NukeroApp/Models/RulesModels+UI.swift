import Foundation
import NukeroSchema

extension RuleAction {
    public var displayName: String {
        switch self {
        case .proxy: return L("Туннель")
        case .direct: return L("Напрямую")
        case .block: return L("Блок")
        }
    }
}
