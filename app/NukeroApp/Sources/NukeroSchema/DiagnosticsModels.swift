import Foundation

public struct DiagnosticsLogsContent: Codable, Equatable, Sendable {
    public let singbox: String
    public let xray: String
    public let pf: String
    public let netwatch: String?
    /// AmneziaWG daemon log; absent on backends that predate the engine.
    public let awg: String?

    public init(singbox: String = "", xray: String = "", pf: String = "", netwatch: String? = nil, awg: String? = nil) {
        self.singbox = singbox
        self.xray = xray
        self.pf = pf
        self.netwatch = netwatch
        self.awg = awg
    }
}

public struct DiagnosticsSystemContent: Codable, Equatable, Sendable {
    public let pfRules: String
    public let dns: String
    public let utun: String

    public init(pfRules: String = "", dns: String = "", utun: String = "") {
        self.pfRules = pfRules
        self.dns = dns
        self.utun = utun
    }
}

public struct DiagnosticsLogsSnapshot: Codable, Equatable, Sendable {
    public let generatedAt: String
    public let logs: DiagnosticsLogsContent
    public let system: DiagnosticsSystemContent

    public init(generatedAt: String, logs: DiagnosticsLogsContent, system: DiagnosticsSystemContent) {
        self.generatedAt = generatedAt
        self.logs = logs
        self.system = system
    }
}
