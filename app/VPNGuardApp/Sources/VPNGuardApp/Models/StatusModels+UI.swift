import Foundation
import VPNGuardSchema

extension UpstreamEngineStatus {
    /// «последнее рукопожатие 12 с назад» for AmneziaWG; nil for Xray, which has no handshake.
    public var handshakeDescription: String? {
        guard kind == .amneziaWG, running else { return nil }
        guard let age = lastHandshakeAgeSec else { return L("рукопожатия ещё не было") }
        return L("последнее рукопожатие %@", "\(VGFormatters.formatAgeAgo(seconds: age))")
    }

    /// Engine name with the AmneziaWG session age: «AmneziaWG · последнее рукопожатие 12 с назад».
    public var summary: String {
        guard let handshake = handshakeDescription else { return kind.title }
        return "\(kind.title) · \(handshake)"
    }
}

extension SystemStatus {
    public var conflictSummary: String? {
        var parts: [String] = []
        if let tunnels = conflictingTunnels, !tunnels.isEmpty {
            parts.append(L("VPN-туннель: %@", "\(tunnels.joined(separator: ", "))"))
        }
        if let proxies = foreignSystemProxies, !proxies.isEmpty {
            parts.append(L("Системный прокси: %@", "\(proxies.joined(separator: ", "))"))
        }
        if let dns = conflictingDns, !dns.isEmpty {
            parts.append("FakeIP DNS: \(dns.joined(separator: ", "))")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }
}

/// Maps protection state transitions to user-facing tunnel notifications.
public enum TunnelTransitionNotice: Equatable {
    case dropped
    case recovered

    public static let minimumInterval: TimeInterval = 60

    public static func event(from old: ProtectionState, to new: ProtectionState) -> TunnelTransitionNotice? {
        switch (old, new) {
        case (.on, .tunnelRecovering):
            return .dropped
        case (.tunnelRecovering, .on):
            return .recovered
        default:
            return nil
        }
    }

    public var title: String {
        switch self {
        case .dropped: return L("VPNGuard: туннель прервался")
        case .recovered: return L("VPNGuard: защита восстановлена")
        }
    }

    public var message: String {
        switch self {
        case .dropped: return L("Kill-Switch блокирует интернет, пока туннель не восстановится. Реальный IP не раскрыт.")
        case .recovered: return L("Туннель снова работает, трафик идёт через сервер.")
        }
    }
}
