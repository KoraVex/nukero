import Foundation

public struct ServerProfile: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let `protocol`: String
    public let host: String
    public let port: Int
    public let transport: String
    public let security: String
    public let sni: String?
    public let flow: String?
    /// The TLS certificate is pinned (`pinnedPeerCertSha256`): even a self-signed one is accepted, only that one.
    public let tlsPinned: Bool
    /// The source asked to skip certificate verification; Xray 26 cannot, so it is verified anyway.
    public let tlsInsecureIgnored: Bool
    public let isActive: Bool
    /// Upstream engine reported by the backend (`xray` / `awg`); nil on older backends.
    public let engine: String?
    /// Optional entry relay server ID for 2-hop Xray `dialerProxy` chaining; nil when direct.
    public let relayServerId: String?
    /// Display name of the attached entry relay server, resolved by the backend.
    public let relayServerName: String?
    /// Optional subscription ID this server was imported from; nil for standalone servers.
    public let subscriptionId: String?
    /// True when a VLESS profile uses non-`"none"` encryption (e.g. ML-KEM-768 PQ).
    public let vlessEncryption: Bool
    /// True when the server left its subscription but is kept because it is active or an entry relay.
    public let orphaned: Bool
    /// Anti-DPI masks (TLS Fragment / UDP Noise) and which of them the transport supports; nil on older backends.
    public let antiDpi: AntiDPIInfo?

    /// Longest display name the backend accepts, counted in Unicode scalars like the
    /// backend's code points (a flag emoji is two).
    public static let nameMaxScalars = 64

    /// The display name the backend will store, or nil when it would reject it: trimmed,
    /// 1...`nameMaxScalars` scalars, no control characters or line/paragraph separators.
    public static func normalizedName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.unicodeScalars.count <= nameMaxScalars else { return nil }
        let forbidden: Set<Unicode.GeneralCategory> = [.control, .lineSeparator, .paragraphSeparator]
        guard !name.unicodeScalars.contains(where: { forbidden.contains($0.properties.generalCategory) }) else {
            return nil
        }
        return name
    }

    /// Profile protocol of servers served by the AmneziaWG engine.
    public static let amneziaWGProtocol = "amneziawg"
    /// Plain WireGuard (no obfuscation): served by the same AmneziaWG engine.
    public static let wireGuardProtocol = "wireguard"

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case `protocol` = "protocol"
        case host
        case port
        case transport
        case security
        case sni
        case flow
        case tlsPinned
        case tlsInsecureIgnored
        case isActive
        case engine
        case relayServerId
        case relayServerName
        case subscriptionId
        case vlessEncryption
        case orphaned
        case antiDpi
    }

    public init(
        id: String,
        name: String,
        protocol: String = "vless",
        host: String,
        port: Int,
        transport: String,
        security: String,
        sni: String? = nil,
        flow: String? = nil,
        tlsPinned: Bool = false,
        tlsInsecureIgnored: Bool = false,
        isActive: Bool = false,
        engine: String? = nil,
        relayServerId: String? = nil,
        relayServerName: String? = nil,
        subscriptionId: String? = nil,
        vlessEncryption: Bool = false,
        orphaned: Bool = false,
        antiDpi: AntiDPIInfo? = nil
    ) {
        self.id = id
        self.name = name
        let cleanProto = `protocol`.trimmingCharacters(in: .whitespacesAndNewlines)
        self.protocol = cleanProto.isEmpty ? "vless" : cleanProto
        self.host = host
        self.port = port
        self.transport = transport
        self.security = security
        self.sni = sni
        self.flow = flow
        self.tlsPinned = tlsPinned
        self.tlsInsecureIgnored = tlsInsecureIgnored
        self.isActive = isActive
        self.engine = engine
        self.relayServerId = relayServerId
        self.relayServerName = relayServerName
        self.subscriptionId = subscriptionId
        self.vlessEncryption = vlessEncryption
        self.orphaned = orphaned
        self.antiDpi = antiDpi
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        let rawProto = try container.decodeIfPresent(String.self, forKey: .protocol)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.protocol = rawProto.isEmpty ? "vless" : rawProto
        self.host = try container.decode(String.self, forKey: .host)
        self.port = try container.decode(Int.self, forKey: .port)
        self.transport = try container.decode(String.self, forKey: .transport)
        self.security = try container.decode(String.self, forKey: .security)
        self.sni = try container.decodeIfPresent(String.self, forKey: .sni)
        self.flow = try container.decodeIfPresent(String.self, forKey: .flow)
        self.tlsPinned = try container.decodeIfPresent(Bool.self, forKey: .tlsPinned) ?? false
        self.tlsInsecureIgnored = try container.decodeIfPresent(Bool.self, forKey: .tlsInsecureIgnored) ?? false
        self.isActive = try container.decodeIfPresent(Bool.self, forKey: .isActive) ?? false
        self.engine = try container.decodeIfPresent(String.self, forKey: .engine)
        self.relayServerId = try container.decodeIfPresent(String.self, forKey: .relayServerId)
        self.relayServerName = try container.decodeIfPresent(String.self, forKey: .relayServerName)
        self.subscriptionId = try container.decodeIfPresent(String.self, forKey: .subscriptionId)
        self.vlessEncryption = try container.decodeIfPresent(Bool.self, forKey: .vlessEncryption) ?? false
        self.orphaned = try container.decodeIfPresent(Bool.self, forKey: .orphaned) ?? false
        self.antiDpi = try? container.decodeIfPresent(AntiDPIInfo.self, forKey: .antiDpi)
    }

    public var isUnencryptedProxy: Bool {
        let proto = self.protocol.lowercased()
        return proto == "socks" || proto == "http"
    }

    public var isAmneziaWG: Bool {
        engineKind == .amneziaWG
    }

    public var engineKind: UpstreamEngineKind {
        if let engine, let kind = UpstreamEngineKind(rawValue: engine) {
            return kind
        }
        let proto = self.protocol.lowercased()
        return proto == Self.amneziaWGProtocol || proto == Self.wireGuardProtocol ? .amneziaWG : .xray
    }
}

/// Answer of `nukero server import --stdin`.
public struct ImportServerResponse: Codable, Sendable {
    public let status: String
    public let server: ServerProfile?
    public let message: String?
    public let detectedFormat: String?
    public let container: String?
    public let skippedContainers: [String]?
    public let warning: String?

    public init(
        status: String,
        server: ServerProfile? = nil,
        message: String? = nil,
        detectedFormat: String? = nil,
        container: String? = nil,
        skippedContainers: [String]? = nil,
        warning: String? = nil
    ) {
        self.status = status
        self.server = server
        self.message = message
        self.detectedFormat = detectedFormat
        self.container = container
        self.skippedContainers = skippedContainers
        self.warning = warning
    }
}

/// Answer of `nukero server update --stdin` with an `{"id", "name"}` rename.
public struct RenameServerResponse: Codable, Sendable {
    public let status: String
    public let serverId: String?
    public let name: String?

    public init(status: String, serverId: String? = nil, name: String? = nil) {
        self.status = status
        self.serverId = serverId
        self.name = name
    }
}

/// Answer of `nukero server update --stdin` with an `{"id", "config"}` replacement.
public struct ReplaceServerResponse: Codable, Sendable {
    public let status: String
    public let serverId: String?
    public let detectedFormat: String?
    public let activated: Bool?
    public let message: String?

    public init(
        status: String,
        serverId: String? = nil,
        detectedFormat: String? = nil,
        activated: Bool? = nil,
        message: String? = nil
    ) {
        self.status = status
        self.serverId = serverId
        self.detectedFormat = detectedFormat
        self.activated = activated
        self.message = message
    }
}

/// Answer of `nukero server update --stdin` with an `{"id", "relayServerId"}` relay update.
public struct SetServerRelayResponse: Codable, Sendable {
    public let status: String
    public let serverId: String?
    public let relayServerId: String?
    public let relayServerName: String?
    public let activated: Bool?
    public let message: String?

    public init(
        status: String,
        serverId: String? = nil,
        relayServerId: String? = nil,
        relayServerName: String? = nil,
        activated: Bool? = nil,
        message: String? = nil
    ) {
        self.status = status
        self.serverId = serverId
        self.relayServerId = relayServerId
        self.relayServerName = relayServerName
        self.activated = activated
        self.message = message
    }
}

public struct SubscriptionUserInfo: Codable, Equatable, Sendable {
    public let upload: Int64?
    public let download: Int64?
    public let total: Int64?
    public let expire: Int64?

    public init(upload: Int64? = nil, download: Int64? = nil, total: Int64? = nil, expire: Int64? = nil) {
        self.upload = upload
        self.download = download
        self.total = total
        self.expire = expire
    }

    public var usedBytes: Int64 {
        let sent = max(0, upload ?? 0)
        let received = max(0, download ?? 0)
        let (sum, overflow) = sent.addingReportingOverflow(received)
        return overflow ? .max : sum
    }
}

/// Public (redacted) subscription metadata returned by `nukero server sub-list --json`.
/// Never contains the raw subscription URL/token; only `urlHost` is exposed.
public struct SubscriptionInfo: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let urlHost: String
    public let updatedAt: Int64
    public let updateIntervalHours: Int
    public let userInfo: SubscriptionUserInfo?
    public let serverCount: Int
    public let announce: String?
    public let webPageUrl: String?
    public let supportUrl: String?
    public let sendHwid: Bool
    /// Id from `SubscriptionUserAgent` (`nukero` when absent).
    public let userAgent: String
    /// Host of an address the provider proposed (`new-url`/`new-domain`), waiting for the owner.
    public let pendingUrlHost: String?
    /// Host of a fallback address the provider proposed (`fallback-url`), waiting for the owner.
    public let pendingFallbackHost: String?
    /// Host of the fallback address the owner approved; used only when the main one fails.
    public let fallbackHost: String?

    public init(
        id: String,
        name: String,
        urlHost: String,
        updatedAt: Int64,
        updateIntervalHours: Int = 24,
        userInfo: SubscriptionUserInfo? = nil,
        serverCount: Int = 0,
        announce: String? = nil,
        webPageUrl: String? = nil,
        supportUrl: String? = nil,
        sendHwid: Bool = false,
        userAgent: String = SubscriptionUserAgent.default.rawValue,
        pendingUrlHost: String? = nil,
        pendingFallbackHost: String? = nil,
        fallbackHost: String? = nil
    ) {
        self.id = id
        self.name = name
        self.urlHost = urlHost
        self.updatedAt = updatedAt
        self.updateIntervalHours = updateIntervalHours
        self.userInfo = userInfo
        self.serverCount = serverCount
        self.announce = announce
        self.webPageUrl = webPageUrl
        self.supportUrl = supportUrl
        self.sendHwid = sendHwid
        self.userAgent = userAgent
        self.pendingUrlHost = pendingUrlHost
        self.pendingFallbackHost = pendingFallbackHost
        self.fallbackHost = fallbackHost
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, urlHost, updatedAt, updateIntervalHours, userInfo, serverCount
        case announce, webPageUrl, supportUrl, sendHwid, userAgent
        case pendingUrlHost, pendingFallbackHost, fallbackHost
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        urlHost = try c.decode(String.self, forKey: .urlHost)
        updatedAt = try c.decode(Int64.self, forKey: .updatedAt)
        updateIntervalHours = try c.decodeIfPresent(Int.self, forKey: .updateIntervalHours) ?? 24
        userInfo = try c.decodeIfPresent(SubscriptionUserInfo.self, forKey: .userInfo)
        serverCount = try c.decodeIfPresent(Int.self, forKey: .serverCount) ?? 0
        announce = try c.decodeIfPresent(String.self, forKey: .announce)
        webPageUrl = try c.decodeIfPresent(String.self, forKey: .webPageUrl)
        supportUrl = try c.decodeIfPresent(String.self, forKey: .supportUrl)
        sendHwid = try c.decodeIfPresent(Bool.self, forKey: .sendHwid) ?? false
        userAgent = try c.decodeIfPresent(String.self, forKey: .userAgent) ?? SubscriptionUserAgent.default.rawValue
        pendingUrlHost = try c.decodeIfPresent(String.self, forKey: .pendingUrlHost)
        pendingFallbackHost = try c.decodeIfPresent(String.self, forKey: .pendingFallbackHost)
        fallbackHost = try c.decodeIfPresent(String.self, forKey: .fallbackHost)
    }
}

/// Format of pasted or dropped server text, recognised locally by its prefix only.
///
/// Secrets are never parsed in the app: the backend decodes and validates the payload.
public enum ServerImportFormat: Equatable, Sendable {
    case vless
    case trojan
    case vmess
    case shadowsocks
    case socks
    case httpProxy
    case hysteria2
    case amneziaKey
    case amneziaWGConf
    case xrayJSON
    case subscription
    case unknown

    /// The backend reads at most 1 MiB from stdin; real profiles are a few KiB.
    public static let maxInputBytes = 1024 * 1024

    /// File types offered by «Выбрать файл…» and accepted by drag-and-drop.
    public static let fileExtensions = ["conf", "vpn", "txt", "json"]

    public static func detect(_ text: String) -> ServerImportFormat {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        if lowered.hasPrefix("vless://") { return .vless }
        if lowered.hasPrefix("trojan://") { return .trojan }
        if lowered.hasPrefix("vmess://") { return .vmess }
        if lowered.hasPrefix("ss://") { return .shadowsocks }
        if lowered.hasPrefix("socks://") || lowered.hasPrefix("socks5://") { return .socks }
        if lowered.hasPrefix("http://") { return .httpProxy }
        if lowered.hasPrefix("hysteria2://") || lowered.hasPrefix("hy2://") { return .hysteria2 }
        if lowered.hasPrefix("vpn://") { return .amneziaKey }
        if lowered.hasPrefix("https://") { return .subscription }
        if trimmed.hasPrefix("{") { return .xrayJSON }
        if containsInterfaceSection(trimmed) { return .amneziaWGConf }
        return .unknown
    }

    private static func containsInterfaceSection(_ text: String) -> Bool {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            return line.lowercased() == "[interface]"
        }
        return false
    }

    public var isRecognized: Bool { self != .unknown }
}

/// Non-secret summary of an AmneziaWG `.conf`: only the `[Peer]` endpoint is read.
public struct AmneziaWGConfPreview: Equatable, Sendable {
    public let host: String
    public let port: Int

    public init(host: String, port: Int) {
        self.host = host
        self.port = port
    }

    public static func parse(_ text: String) -> AmneziaWGConfPreview? {
        var inPeer = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inPeer = line.lowercased() == "[peer]"
                continue
            }
            guard inPeer, let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            guard key == "endpoint" else { continue }
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            guard let colon = value.lastIndex(of: ":"),
                  let port = Int(value[value.index(after: colon)...]),
                  (1...65535).contains(port) else { return nil }
            let host = String(value[..<colon]).trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
            return host.isEmpty ? nil : AmneziaWGConfPreview(host: host, port: port)
        }
        return nil
    }

    /// Keys that turn standard WireGuard into AmneziaWG; only key names are read, never values.
    private static let obfuscationKeys: Set<String> = [
        "jc", "jmin", "jmax", "s1", "s2", "s3", "s4", "h1", "h2", "h3", "h4",
        "i1", "i2", "i3", "i4", "i5", "headerprotectionkey", "contentpaddingaddition",
        "randomtrailers", "disablecookies",
    ]

    /// True when the `[Interface]` sets no obfuscation key: a plain WireGuard config.
    public static func isPlainWireGuard(_ text: String) -> Bool {
        var inInterface = false
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inInterface = line.lowercased() == "[interface]"
                continue
            }
            guard inInterface, !line.hasPrefix("#"), !line.hasPrefix(";"), let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if obfuscationKeys.contains(key), !value.isEmpty, value != "0" {
                return false
            }
        }
        return true
    }
}

public struct ServerPingResult: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    @ExplicitNull public var ip: String?
    public let port: Int
    @ExplicitNull public var latencyMs: Int?
    public let reachable: Bool
    @ExplicitNull public var error: String?

    public init(
        id: String,
        name: String,
        host: String,
        ip: String?,
        port: Int,
        latencyMs: Int?,
        reachable: Bool,
        error: String?
    ) {
        self.id = id
        self.name = name
        self.host = host
        self._ip = ExplicitNull(wrappedValue: ip)
        self.port = port
        self._latencyMs = ExplicitNull(wrappedValue: latencyMs)
        self.reachable = reachable
        self._error = ExplicitNull(wrappedValue: error)
    }
}

public struct UpdateCheckResult: Codable, Equatable, Sendable {
    public let updateAvailable: Bool
    public let backendUpdateNeeded: Bool
    public let frontendUpdateNeeded: Bool
    public let remoteAheadCount: Int
    public let localDirty: Bool
    public let headCommit: String
    public let installedBackendHash: String
    public let currentBackendHash: String
    public let installedFrontendHash: String
    public let currentFrontendHash: String
    public let fetchFailed: Bool?

    public init(
        updateAvailable: Bool,
        backendUpdateNeeded: Bool,
        frontendUpdateNeeded: Bool,
        remoteAheadCount: Int,
        localDirty: Bool,
        headCommit: String,
        installedBackendHash: String,
        currentBackendHash: String,
        installedFrontendHash: String,
        currentFrontendHash: String,
        fetchFailed: Bool? = nil
    ) {
        self.updateAvailable = updateAvailable
        self.backendUpdateNeeded = backendUpdateNeeded
        self.frontendUpdateNeeded = frontendUpdateNeeded
        self.remoteAheadCount = remoteAheadCount
        self.localDirty = localDirty
        self.headCommit = headCommit
        self.installedBackendHash = installedBackendHash
        self.currentBackendHash = currentBackendHash
        self.installedFrontendHash = installedFrontendHash
        self.currentFrontendHash = currentFrontendHash
        self.fetchFailed = fetchFailed
    }
}

public struct VlessParsedPreview: Equatable, Sendable {
    public let name: String
    public let `protocol`: String
    public let host: String
    public let port: Int
    public let transport: String
    public let security: String
    public let sni: String
    public let flow: String
    /// The link/JSON asked to skip TLS verification (no longer possible with Xray 26).
    public let insecureRequested: Bool
    /// The link/JSON pins the server certificate.
    public let pinned: Bool

    public init(
        name: String,
        protocol: String = "vless",
        host: String,
        port: Int,
        transport: String,
        security: String,
        sni: String,
        flow: String,
        insecureRequested: Bool = false,
        pinned: Bool = false
    ) {
        self.name = name
        self.protocol = `protocol`
        self.host = host
        self.port = port
        self.transport = transport
        self.security = security
        self.sni = sni
        self.flow = flow
        self.insecureRequested = insecureRequested
        self.pinned = pinned
    }
}
