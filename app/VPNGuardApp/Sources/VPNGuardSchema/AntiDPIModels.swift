import Foundation

/// TLS ClientHello fragmentation (`streamSettings.finalmask.tcp[].type = "fragment"`, ADR 0008).
public struct TLSFragmentSettings: Codable, Equatable, Sendable {
    public var packets: String
    public var length: String
    public var interval: String

    public static let recommended = TLSFragmentSettings(packets: "tlshello", length: "100-200", interval: "10-20")

    public init(packets: String, length: String, interval: String) {
        self.packets = packets
        self.length = length
        self.interval = interval
    }
}

/// UDP noise before the first datagram (`streamSettings.finalmask.udp[].type = "noise"`, ADR 0008).
public struct UDPNoiseSettings: Codable, Equatable, Sendable {
    public var rand: String
    public var delay: String

    public static let recommended = UDPNoiseSettings(rand: "10-20", delay: "10-16")

    public init(rand: String, delay: String) {
        self.rand = rand
        self.delay = delay
    }
}

/// Which anti-DPI mask a server's transport can use: TLS fragmentation only makes sense on
/// TCP-based transports, UDP noise only on UDP transports (Hysteria 2). AmneziaWG has its own junk.
public enum AntiDPIApplicability: String, Codable, Sendable {
    case tcp
    case udp
    case none
}

/// Anti-DPI state of one server as reported by `vpnguard server list --json`.
public struct AntiDPIInfo: Codable, Equatable, Sendable {
    public let applicability: AntiDPIApplicability
    public let tlsFragment: TLSFragmentSettings?
    public let udpNoise: UDPNoiseSettings?
    /// REALITY already mimics a real TLS handshake; fragmenting it can break the handshake.
    public let reality: Bool

    public init(
        applicability: AntiDPIApplicability,
        tlsFragment: TLSFragmentSettings? = nil,
        udpNoise: UDPNoiseSettings? = nil,
        reality: Bool = false
    ) {
        self.applicability = applicability
        self.tlsFragment = tlsFragment
        self.udpNoise = udpNoise
        self.reality = reality
    }
}

/// Change to one anti-DPI mask: leave as is, turn off, or set.
public enum AntiDPIChange<Value: Equatable & Sendable>: Equatable, Sendable {
    case unchanged
    case off
    case set(Value)
}

/// `vpnguard server update --stdin` response to an `antiDpi` request.
public struct SetAntiDPIResponse: Codable, Sendable {
    /// `ok` — saved (and applied if live); `unverified` — nothing saved: the connectivity
    /// preflight could not reach the server with or without the change (`reason` says why).
    public let status: String
    public let serverId: String?
    public let antiDpi: AntiDPIInfo?
    public let activated: Bool?
    public let reason: String?

    public init(status: String, serverId: String?, antiDpi: AntiDPIInfo?, activated: Bool?, reason: String? = nil) {
        self.status = status
        self.serverId = serverId
        self.antiDpi = antiDpi
        self.activated = activated
        self.reason = reason
    }

    public var isUnverified: Bool { status == "unverified" }
}

/// What the app did with an anti-DPI change.
public enum AntiDPIApplyOutcome: Equatable, Sendable {
    case applied
    /// Not saved: the server could not be reached with or without the change.
    case unverified(reason: String)
    case failed
}
