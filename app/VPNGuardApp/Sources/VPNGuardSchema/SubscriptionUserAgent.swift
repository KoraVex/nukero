import Foundation

/// Closed list of `User-Agent` values a subscription fetch may send (ADR 0005, v3).
///
/// Subscription panels (Marzban, Marzneshin, Remnawave, 3x-ui, ...) pick the response format from the
/// request's `User-Agent`. Only values whose responses the parser already understands (base64 link list,
/// plain links, Xray JSON) are listed; Clash / sing-box clients and Happ are deliberately excluded.
/// There is no free-text option: an unknown id is rejected by the root CLI and by the worker.
public enum SubscriptionUserAgent: String, CaseIterable, Sendable, Equatable {
    case vpnguard
    case v2rayng
    case v2rayn

    public static let `default`: SubscriptionUserAgent = .vpnguard

    /// Header value sent on the wire.
    public var headerValue: String {
        switch self {
        case .vpnguard: return "VPNGuard/\(VPNGuardVersion.current)"
        case .v2rayng: return "v2rayNG/1.10.0"
        case .v2rayn: return "v2rayN/7.0.0"
        }
    }

    /// Appended to subscription fetch/parse failures so the app can offer another User-Agent.
    public static let errorHint = "Try a different User-Agent for this subscription."

    /// Absent / empty means the default (backward compatible with records written before this field).
    /// A non-empty unknown id throws, so a typo can never silently fall back or reach the wire.
    public static func parse(_ raw: String?) throws -> SubscriptionUserAgent {
        guard let raw else { return .default }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .default }
        guard let value = SubscriptionUserAgent(rawValue: trimmed.lowercased()) else {
            throw SubscriptionUserAgentError.unknownId
        }
        return value
    }
}

public enum SubscriptionUserAgentError: Error, Equatable, CustomStringConvertible {
    case unknownId

    public var description: String {
        let ids = SubscriptionUserAgent.allCases.map(\.rawValue).joined(separator: ", ")
        return "Unknown subscription userAgent id (allowed: \(ids))"
    }
}
