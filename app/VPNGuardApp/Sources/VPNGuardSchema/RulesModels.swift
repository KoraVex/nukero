import Foundation

public enum RuleAction: String, Codable, CaseIterable, Identifiable, Sendable {
    case proxy = "proxy"
    case direct = "direct"
    case block = "block"

    public var id: String { rawValue }
}

public struct AppRule: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var bundlePath: String
    public var action: RuleAction
    public var enabled: Bool

    public init(id: String = UUID().uuidString, name: String, bundlePath: String, action: RuleAction = .proxy, enabled: Bool = true) {
        self.id = id
        self.name = name
        self.bundlePath = bundlePath
        self.action = action
        self.enabled = enabled
    }
}

public struct DomainRule: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var domain: String
    public var action: RuleAction
    public var enabled: Bool

    public init(id: String = UUID().uuidString, domain: String, action: RuleAction = .proxy, enabled: Bool = true) {
        self.id = id
        self.domain = domain
        self.action = action
        self.enabled = enabled
    }
}

public struct PresetsConfig: Codable, Equatable, Sendable {
    public var aiServicesProxy: Bool
    public var ruDirect: Bool
    public var blockQuic: Bool
    /// UDP (calls, games, WebRTC) through the tunnel; off = non-direct UDP is rejected fail-closed.
    public var udpProxy: Bool

    public init(aiServicesProxy: Bool = true, ruDirect: Bool = true, blockQuic: Bool = true, udpProxy: Bool = true) {
        self.aiServicesProxy = aiServicesProxy
        self.ruDirect = ruDirect
        self.blockQuic = blockQuic
        self.udpProxy = udpProxy
    }

    private enum CodingKeys: String, CodingKey {
        case aiServicesProxy, ruDirect, blockQuic, udpProxy
    }

    /// Missing keys fall back to the backend defaults so rules.json written by older versions still decodes.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        aiServicesProxy = try container.decodeIfPresent(Bool.self, forKey: .aiServicesProxy) ?? true
        ruDirect = try container.decodeIfPresent(Bool.self, forKey: .ruDirect) ?? true
        blockQuic = try container.decodeIfPresent(Bool.self, forKey: .blockQuic) ?? true
        udpProxy = try container.decodeIfPresent(Bool.self, forKey: .udpProxy) ?? true
    }
}

public struct UserRules: Codable, Equatable, Sendable {
    public var apps: [AppRule]
    public var domains: [DomainRule]
    public var presets: PresetsConfig

    public init(apps: [AppRule], domains: [DomainRule], presets: PresetsConfig) {
        self.apps = apps
        self.domains = domains
        self.presets = presets
    }

    public static var empty: UserRules {
        UserRules(
            apps: [],
            domains: [],
            presets: PresetsConfig(aiServicesProxy: true, ruDirect: true, blockQuic: true, udpProxy: true)
        )
    }
}
