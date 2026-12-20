import Foundation

public enum ExitIPState: Equatable, Sendable {
    case idle
    case loading
    case resolved(String)
    case failed
}

public enum ProtectionState: Equatable, Sendable {
    case off
    case turningOn
    case on(exitIP: ExitIPState)
    case tunnelRecovering
    case turningOff

    public var isProtectionActive: Bool {
        if case .on = self { return true }
        return false
    }

    public var isKillSwitchArmed: Bool {
        switch self {
        case .on, .tunnelRecovering:
            return true
        case .off, .turningOn, .turningOff:
            return false
        }
    }

    public var isTunnelRecovering: Bool {
        self == .tunnelRecovering
    }

    public var isTogglingPower: Bool {
        self == .turningOn || self == .turningOff
    }

    public var isResolvingExitIP: Bool {
        if case .on(.loading) = self { return true }
        return false
    }
}

public struct DaemonProcessInfo: Codable, Equatable, Sendable {
    public let running: Bool
    public let pid: Int?
    public let gid: String?
    public let user: String?

    public init(running: Bool, pid: Int?, gid: String?, user: String?) {
        self.running = running
        self.pid = pid
        self.gid = gid
        self.user = user
    }

    enum CodingKeys: String, CodingKey {
        case running, pid, gid, user
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        running = try container.decode(Bool.self, forKey: .running)
        pid = try container.decodeIfPresent(Int.self, forKey: .pid)
        user = try container.decodeIfPresent(String.self, forKey: .user)

        if let intGid = try? container.decodeIfPresent(Int.self, forKey: .gid) {
            gid = String(intGid)
        } else {
            gid = try container.decodeIfPresent(String.self, forKey: .gid)
        }
    }
}

/// Upstream proxy engine behind the loopback SOCKS/HTTP ports (GID 889): exactly one runs at a time.
public enum UpstreamEngineKind: String, Codable, Equatable, CaseIterable, Sendable {
    case xray
    case amneziaWG = "awg"

    public var title: String {
        switch self {
        case .xray: return "Xray"
        case .amneziaWG: return "AmneziaWG"
        }
    }
}

/// `upstream` block of `nukero status --json`; absent on backends that predate AmneziaWG.
public struct UpstreamEngineStatus: Codable, Equatable, Sendable {
    /// AmneziaWG re-handshakes every 120 s while traffic flows; the backend treats an older
    /// handshake as a dead session (`AWG_HANDSHAKE_FRESH_SEC`), the app uses the same bound.
    public static let handshakeFreshSeconds = NukeroConstants.awgHandshakeFreshSec

    public let engine: String
    public let running: Bool
    public let pid: Int?
    public let user: String?
    public let gid: String?
    public let lastHandshakeAgeSec: Int?

    public init(engine: String, running: Bool, pid: Int? = nil, user: String? = nil, gid: String? = nil, lastHandshakeAgeSec: Int? = nil) {
        self.engine = engine
        self.running = running
        self.pid = pid
        self.user = user
        self.gid = gid
        self.lastHandshakeAgeSec = lastHandshakeAgeSec
    }

    enum CodingKeys: String, CodingKey {
        case engine, running, pid, user, gid, lastHandshakeAgeSec
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        engine = try container.decodeIfPresent(String.self, forKey: .engine) ?? UpstreamEngineKind.xray.rawValue
        running = try container.decodeIfPresent(Bool.self, forKey: .running) ?? false
        pid = try container.decodeIfPresent(Int.self, forKey: .pid)
        user = try container.decodeIfPresent(String.self, forKey: .user)
        if let intGid = try? container.decodeIfPresent(Int.self, forKey: .gid) {
            gid = String(intGid)
        } else {
            gid = try container.decodeIfPresent(String.self, forKey: .gid)
        }
        lastHandshakeAgeSec = try container.decodeIfPresent(Int.self, forKey: .lastHandshakeAgeSec)
    }

    /// Unknown engine names (a newer backend) fall back to Xray wording rather than failing decoding.
    public var kind: UpstreamEngineKind {
        UpstreamEngineKind(rawValue: engine) ?? .xray
    }

    public var process: DaemonProcessInfo {
        DaemonProcessInfo(running: running, pid: pid, gid: gid, user: user)
    }

    /// A running AmneziaWG daemon whose session is missing or older than the backend's bound.
    public var isHandshakeStale: Bool {
        guard kind == .amneziaWG, running else { return false }
        guard let age = lastHandshakeAgeSec else { return true }
        return age > Self.handshakeFreshSeconds
    }
}

/// Automatic failover as `nukero status --json` reports it (`failover` block): the owner's
/// setting plus the state nukero-netwatch last published. netwatch owns the switching; the app
/// only shows it and changes the setting.
public struct FailoverStatus: Codable, Equatable, Sendable {
    public enum Phase: String, Equatable, Sendable {
        case idle, healthy, degraded, repairing, switching, cooldown
    }

    public struct Switch: Codable, Equatable, Sendable {
        public let reason: String
        /// Unix seconds.
        public let at: TimeInterval
        public let fromServerId: String?
        public let toServerId: String?

        public init(reason: String, at: TimeInterval, fromServerId: String?, toServerId: String?) {
            self.reason = reason
            self.at = at
            self.fromServerId = fromServerId
            self.toServerId = toServerId
        }

        public var isFailback: Bool { reason == "failback" }
        public var date: Date { Date(timeIntervalSince1970: at) }
    }

    public struct State: Codable, Equatable, Sendable {
        public let phase: String?
        public let updatedAt: TimeInterval?
        public let lastProbeOk: Bool?
        public let latencyMs: Int?
        public let consecutiveFailures: Int?
        public let cooldownUntil: TimeInterval?
        public let nextFailbackAt: TimeInterval?
        public let activeServerId: String?
        public let preferredServerId: String?
        public let lastSwitch: Switch?

        public init(phase: String?, updatedAt: TimeInterval? = nil, lastProbeOk: Bool? = nil, latencyMs: Int? = nil,
                    consecutiveFailures: Int? = nil, cooldownUntil: TimeInterval? = nil, nextFailbackAt: TimeInterval? = nil,
                    activeServerId: String? = nil, preferredServerId: String? = nil, lastSwitch: Switch? = nil) {
            self.phase = phase
            self.updatedAt = updatedAt
            self.lastProbeOk = lastProbeOk
            self.latencyMs = latencyMs
            self.consecutiveFailures = consecutiveFailures
            self.cooldownUntil = cooldownUntil
            self.nextFailbackAt = nextFailbackAt
            self.activeServerId = activeServerId
            self.preferredServerId = preferredServerId
            self.lastSwitch = lastSwitch
        }
    }

    public let enabled: Bool
    /// Automatic return to the preferred server (`nukero failover failback on|off`);
    /// `nil` from backends before the setting existed (they always fail back).
    public let failback: Bool?
    public let state: State?
    /// Owner's backup server priority for automatic failover; `nil` = automatic order
    /// (also from backends before the setting existed).
    public let order: [String]?
    /// Servers never chosen automatically; `[]` when missing.
    public let excluded: [String]

    private enum CodingKeys: String, CodingKey {
        case enabled, failback, state, order, excluded
    }

    public init(enabled: Bool, failback: Bool? = nil, state: State?, order: [String]? = nil, excluded: [String] = []) {
        self.enabled = enabled
        self.failback = failback
        self.state = state
        self.order = order
        self.excluded = excluded
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try container.decode(Bool.self, forKey: .enabled)
        failback = try container.decodeIfPresent(Bool.self, forKey: .failback)
        state = try container.decodeIfPresent(State.self, forKey: .state)
        order = try container.decodeIfPresent([String].self, forKey: .order)
        excluded = try container.decodeIfPresent([String].self, forKey: .excluded) ?? []
    }

    public var phase: Phase? { state?.phase.flatMap(Phase.init(rawValue:)) }

    /// netwatch is repairing the tunnel or switching servers right now.
    public var isActing: Bool { phase == .repairing || phase == .switching }

    /// End of the wait after a cycle that found no working server, while it lasts.
    public func cooldownEnd(now: Date = Date()) -> Date? {
        guard phase == .cooldown, let ts = state?.cooldownUntil, ts > now.timeIntervalSince1970 else { return nil }
        return Date(timeIntervalSince1970: ts)
    }

    /// Running on a fallback: the preferred server is known and is not the active one.
    public var isOnFallback: Bool {
        guard let preferred = state?.preferredServerId, let active = state?.activeServerId else { return false }
        return preferred != active
    }
}

public struct SystemStatus: Codable, Equatable, Sendable {
    public let isProtectionOn: Bool
    public let pfActive: Bool?
    public let utunActive: Bool?
    public let coresAlive: Bool?
    public let pfReadable: Bool?
    public let pfEnabled: Bool
    public let pfRulesCount: Int
    public let pfBlockedPackets: Int
    public let xrayRunning: DaemonProcessInfo
    public let singboxRunning: DaemonProcessInfo
    public let utunInterface: String?
    public let conflictingTunnels: [String]?
    public let foreignSystemProxies: [String]?
    public let conflictingDns: [String]?
    public let dnsWarnings: [String]?
    public let networkWarnings: [String]?
    public private(set) var exitIp: String?
    public private(set) var exitLocation: String?

    public func retainingExit(from previous: SystemStatus) -> SystemStatus {
        var current = self
        current.exitIp = previous.exitIp
        current.exitLocation = previous.exitLocation
        return current
    }

    public var tunnelConfirmed: Bool {
        pfReadable != false && isProtectionOn && pfEnabled && pfActive == true && utunActive == true && utunInterface == "utun99"
            && singboxRunning.running && upstreamProcess.running && coresAlive != false && captivePauseActive != true
    }
    public let relayIp: String?
    public let activeServerId: String?
    public let activeServerName: String?
    public let clashApiUrl: String?
    public let clashApiSecret: String?
    public let pauseUntil: TimeInterval?
    public let netwatchActive: Bool?
    public let captivePauseActive: Bool?
    public let upstream: UpstreamEngineStatus?
    /// `nil` from backends before 3.4.0, which have no netwatch failover.
    public let failover: FailoverStatus?
    /// True when a background subscription refresh updated the active server config without disrupting the live session.
    public let needsReconnect: Bool?

    public init(
        isProtectionOn: Bool,
        pfActive: Bool? = nil,
        utunActive: Bool? = nil,
        coresAlive: Bool? = nil,
        pfEnabled: Bool,
        pfRulesCount: Int,
        pfBlockedPackets: Int,
        xrayRunning: DaemonProcessInfo,
        singboxRunning: DaemonProcessInfo,
        utunInterface: String?,
        conflictingTunnels: [String]?,
        foreignSystemProxies: [String]?,
        conflictingDns: [String]?,
        dnsWarnings: [String]?,
        networkWarnings: [String]? = nil,
        exitIp: String?,
        exitLocation: String?,
        relayIp: String?,
        activeServerId: String?,
        activeServerName: String?,
        clashApiUrl: String?,
        clashApiSecret: String?,
        pauseUntil: TimeInterval?,
        netwatchActive: Bool?,
        captivePauseActive: Bool? = nil,
        upstream: UpstreamEngineStatus? = nil,
        failover: FailoverStatus? = nil,
        needsReconnect: Bool? = nil
    ) {
        self.isProtectionOn = isProtectionOn
        self.pfActive = pfActive
        self.utunActive = utunActive
        self.coresAlive = coresAlive
        self.pfReadable = nil
        self.pfEnabled = pfEnabled
        self.pfRulesCount = pfRulesCount
        self.pfBlockedPackets = pfBlockedPackets
        self.xrayRunning = xrayRunning
        self.singboxRunning = singboxRunning
        self.utunInterface = utunInterface
        self.conflictingTunnels = conflictingTunnels
        self.foreignSystemProxies = foreignSystemProxies
        self.conflictingDns = conflictingDns
        self.dnsWarnings = dnsWarnings
        self.networkWarnings = networkWarnings
        self.exitIp = exitIp
        self.exitLocation = exitLocation
        self.relayIp = relayIp
        self.activeServerId = activeServerId
        self.activeServerName = activeServerName
        self.clashApiUrl = clashApiUrl
        self.clashApiSecret = clashApiSecret
        self.pauseUntil = pauseUntil
        self.netwatchActive = netwatchActive
        self.captivePauseActive = captivePauseActive
        self.upstream = upstream
        self.failover = failover
        self.needsReconnect = needsReconnect
    }

    enum CodingKeys: String, CodingKey {
        case isProtectionOn
        case pfActive
        case utunActive
        case coresAlive
        case pfReadable
        case pfEnabled
        case pfRulesCount
        case pfBlockedPackets
        case xrayRunning
        case singboxRunning
        case utunInterface
        case conflictingTunnels
        case foreignSystemProxies
        case conflictingDns
        case dnsWarnings
        case networkWarnings
        case exitIp
        case exitLocation
        case relayIp
        case activeServerId
        case activeServerName
        case clashApiUrl
        case clashApiSecret
        case pauseUntil
        case netwatchActive
        case captivePauseActive
        case upstream
        case failover
        case needsReconnect
    }

    private enum LegacySnakeCodingKeys: String, CodingKey {
        case pfActive = "pf_active"
        case utunActive = "utun_active"
        case coresAlive = "cores_alive"
        case netwatchActive = "netwatch_active"
        case captivePauseActive = "captive_pause_active"
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let legacy = try decoder.container(keyedBy: LegacySnakeCodingKeys.self)

        isProtectionOn = try container.decode(Bool.self, forKey: .isProtectionOn)
        pfActive = try container.decodeIfPresent(Bool.self, forKey: .pfActive)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .pfActive)
        utunActive = try container.decodeIfPresent(Bool.self, forKey: .utunActive)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .utunActive)
        coresAlive = try container.decodeIfPresent(Bool.self, forKey: .coresAlive)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .coresAlive)
        pfReadable = try container.decodeIfPresent(Bool.self, forKey: .pfReadable)
        pfEnabled = try container.decode(Bool.self, forKey: .pfEnabled)
        pfRulesCount = try container.decode(Int.self, forKey: .pfRulesCount)
        pfBlockedPackets = try container.decode(Int.self, forKey: .pfBlockedPackets)
        xrayRunning = try container.decode(DaemonProcessInfo.self, forKey: .xrayRunning)
        singboxRunning = try container.decode(DaemonProcessInfo.self, forKey: .singboxRunning)
        utunInterface = try container.decodeIfPresent(String.self, forKey: .utunInterface)
        conflictingTunnels = try container.decodeIfPresent([String].self, forKey: .conflictingTunnels)
        foreignSystemProxies = try container.decodeIfPresent([String].self, forKey: .foreignSystemProxies)
        conflictingDns = try container.decodeIfPresent([String].self, forKey: .conflictingDns)
        dnsWarnings = try container.decodeIfPresent([String].self, forKey: .dnsWarnings)
        networkWarnings = try container.decodeIfPresent([String].self, forKey: .networkWarnings)
        exitIp = try container.decodeIfPresent(String.self, forKey: .exitIp)
        exitLocation = try container.decodeIfPresent(String.self, forKey: .exitLocation)
        relayIp = try container.decodeIfPresent(String.self, forKey: .relayIp)
        activeServerId = try container.decodeIfPresent(String.self, forKey: .activeServerId)
        activeServerName = try container.decodeIfPresent(String.self, forKey: .activeServerName)
        clashApiUrl = try container.decodeIfPresent(String.self, forKey: .clashApiUrl)
        clashApiSecret = try container.decodeIfPresent(String.self, forKey: .clashApiSecret)
        pauseUntil = try container.decodeIfPresent(TimeInterval.self, forKey: .pauseUntil)
        netwatchActive = try container.decodeIfPresent(Bool.self, forKey: .netwatchActive)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .netwatchActive)
        captivePauseActive = try container.decodeIfPresent(Bool.self, forKey: .captivePauseActive)
            ?? legacy.decodeIfPresent(Bool.self, forKey: .captivePauseActive)
        upstream = try? container.decodeIfPresent(UpstreamEngineStatus.self, forKey: .upstream)
        failover = try? container.decodeIfPresent(FailoverStatus.self, forKey: .failover)
        needsReconnect = try? container.decodeIfPresent(Bool.self, forKey: .needsReconnect)
    }

    /// Active upstream engine; backends without the `upstream` block only run Xray.
    public var upstreamEngine: UpstreamEngineKind {
        upstream?.kind ?? .xray
    }

    /// Daemon process of the active upstream engine (Xray's `xrayRunning` on older backends).
    public var upstreamProcess: DaemonProcessInfo {
        upstream?.process ?? xrayRunning
    }

    public var hasHardConflicts: Bool {
        !(conflictingTunnels ?? []).isEmpty
            || !(foreignSystemProxies ?? []).isEmpty
            || !(conflictingDns ?? []).isEmpty
    }

    /// Non-blocking advisories (DNS hygiene, IPv6-only uplink) shown as a soft warning banner.
    public var advisoryWarnings: [String] {
        var seen = Set<String>()
        return ((networkWarnings ?? []) + (dnsWarnings ?? [])).filter { !$0.isEmpty && seen.insert($0).inserted }
    }

    public static var initial: SystemStatus {
        SystemStatus(
            isProtectionOn: false,
            pfActive: nil,
            utunActive: nil,
            coresAlive: nil,
            pfEnabled: false,
            pfRulesCount: 0,
            pfBlockedPackets: 0,
            xrayRunning: DaemonProcessInfo(running: false, pid: nil, gid: nil, user: nil),
            singboxRunning: DaemonProcessInfo(running: false, pid: nil, gid: nil, user: nil),
            utunInterface: nil,
            conflictingTunnels: nil,
            foreignSystemProxies: nil,
            conflictingDns: nil,
            dnsWarnings: nil,
            exitIp: nil,
            exitLocation: nil,
            relayIp: nil,
            activeServerId: nil,
            activeServerName: nil,
            clashApiUrl: nil,
            clashApiSecret: nil,
            pauseUntil: nil,
            netwatchActive: nil,
            captivePauseActive: nil
        )
    }
}
