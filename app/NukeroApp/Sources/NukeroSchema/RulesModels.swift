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

public struct IPRule: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var cidr: String
    public var action: RuleAction
    public var enabled: Bool

    public init(id: String = UUID().uuidString, cidr: String, action: RuleAction = .proxy, enabled: Bool = true) {
        self.id = id
        self.cidr = cidr
        self.action = action
        self.enabled = enabled
    }
}

public enum RemoteDNSPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case cloudflare = "cloudflare"
    case quad9 = "quad9"
    case google = "google"
    case adguard = "adguard"
    case custom = "custom"

    public var id: String { rawValue }
}

public enum DirectDNSPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case yandex = "yandex"
    case cloudflare = "cloudflare"
    case custom = "custom"

    public var id: String { rawValue }
}

public struct DNSUpstreamConfig: Codable, Equatable, Sendable {
    public var preset: String
    public var server: String?
    public var port: Int?
    public var path: String?
    public var serverName: String?

    public init(
        preset: String,
        server: String? = nil,
        port: Int? = nil,
        path: String? = nil,
        serverName: String? = nil
    ) {
        self.preset = preset
        self.server = server
        self.port = port
        self.path = path
        self.serverName = serverName
    }

    public static let defaultRemote = DNSUpstreamConfig(preset: RemoteDNSPreset.cloudflare.rawValue)
    public static let defaultDirect = DNSUpstreamConfig(preset: DirectDNSPreset.yandex.rawValue)
}

public struct DNSConfig: Codable, Equatable, Sendable {
    public var remote: DNSUpstreamConfig
    public var direct: DNSUpstreamConfig

    public init(
        remote: DNSUpstreamConfig = .defaultRemote,
        direct: DNSUpstreamConfig = .defaultDirect
    ) {
        self.remote = remote
        self.direct = direct
    }

    public static let `default` = DNSConfig()

    private enum CodingKeys: String, CodingKey {
        case remote, direct
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        remote = try c.decodeIfPresent(DNSUpstreamConfig.self, forKey: .remote) ?? .defaultRemote
        direct = try c.decodeIfPresent(DNSUpstreamConfig.self, forKey: .direct) ?? .defaultDirect
    }
}

public struct PresetsConfig: Codable, Equatable, Sendable {
    public var aiServicesProxy: Bool
    public var ruDirect: Bool
    public var blockQuic: Bool
    /// UDP (calls, games, WebRTC) through the tunnel; off = non-direct UDP is rejected fail-closed.
    public var udpProxy: Bool
    /// Block advertising domains via bundled `geosite-category-ads-all.srs` rule-set.
    public var blockAds: Bool

    public init(
        aiServicesProxy: Bool = true,
        ruDirect: Bool = true,
        blockQuic: Bool = true,
        udpProxy: Bool = true,
        blockAds: Bool = false
    ) {
        self.aiServicesProxy = aiServicesProxy
        self.ruDirect = ruDirect
        self.blockQuic = blockQuic
        self.udpProxy = udpProxy
        self.blockAds = blockAds
    }

    private enum CodingKeys: String, CodingKey {
        case aiServicesProxy, ruDirect, blockQuic, udpProxy, blockAds
    }

    /// Missing keys fall back to the backend defaults so rules.json written by older versions still decodes.
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        aiServicesProxy = try container.decodeIfPresent(Bool.self, forKey: .aiServicesProxy) ?? true
        ruDirect = try container.decodeIfPresent(Bool.self, forKey: .ruDirect) ?? true
        blockQuic = try container.decodeIfPresent(Bool.self, forKey: .blockQuic) ?? true
        udpProxy = try container.decodeIfPresent(Bool.self, forKey: .udpProxy) ?? true
        blockAds = try container.decodeIfPresent(Bool.self, forKey: .blockAds) ?? false
    }
}

public struct UserRules: Codable, Equatable, Sendable {
    public var apps: [AppRule]
    public var domains: [DomainRule]
    public var ipRules: [IPRule]
    public var presets: PresetsConfig
    public var dns: DNSConfig

    public init(
        apps: [AppRule],
        domains: [DomainRule],
        ipRules: [IPRule] = [],
        presets: PresetsConfig,
        dns: DNSConfig = .default
    ) {
        self.apps = apps
        self.domains = domains
        self.ipRules = ipRules
        self.presets = presets
        self.dns = dns
    }

    private enum CodingKeys: String, CodingKey {
        case apps, domains, ipRules, presets, dns
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        apps = try c.decodeIfPresent([AppRule].self, forKey: .apps) ?? []
        domains = try c.decodeIfPresent([DomainRule].self, forKey: .domains) ?? []
        ipRules = try c.decodeIfPresent([IPRule].self, forKey: .ipRules) ?? []
        presets = try c.decodeIfPresent(PresetsConfig.self, forKey: .presets) ?? PresetsConfig()
        dns = try c.decodeIfPresent(DNSConfig.self, forKey: .dns) ?? .default
    }

    public static var empty: UserRules {
        UserRules(
            apps: [],
            domains: [],
            ipRules: [],
            presets: PresetsConfig(aiServicesProxy: true, ruDirect: true, blockQuic: true, udpProxy: true, blockAds: false),
            dns: .default
        )
    }
}
