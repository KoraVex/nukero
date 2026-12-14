import Foundation
import VPNGuardSchema

extension RuleAction {
    public var displayName: String {
        switch self {
        case .proxy: return L("Туннель")
        case .direct: return L("Напрямую")
        case .block: return L("Блок")
        }
    }

    public var iconName: String {
        switch self {
        case .proxy: return "shield.fill"
        case .direct: return "arrow.triangle.turn.up.right.diamond.fill"
        case .block: return "xmark.octagon.fill"
        }
    }
}
