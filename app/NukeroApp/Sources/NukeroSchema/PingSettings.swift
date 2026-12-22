import Foundation

/// Where `server ping` and «Проверить текущее соединение» send their HTTPS `generate_204` probe.
/// A closed list: the root CLI and the probe worker accept nothing else, so a ping can never be
/// pointed at an arbitrary host.
public enum PingProbeTarget: String, CaseIterable, Codable, Sendable, Identifiable {
    case gstatic
    case cloudflare

    public var id: String { rawValue }

    public var url: String {
        switch self {
        case .gstatic: return "https://www.gstatic.com/generate_204"
        case .cloudflare: return "https://cp.cloudflare.com/generate_204"
        }
    }

    public var title: String {
        switch self {
        case .gstatic: return "Google (gstatic.com)"
        case .cloudflare: return "Cloudflare (cp.cloudflare.com)"
        }
    }

    /// The target whose URL this is, or nil for anything outside the list.
    public static func matching(url: String) -> PingProbeTarget? {
        allCases.first { $0.url == url }
    }
}

/// Owner-chosen ping settings, sent as JSON to `nukero server ping --json --stdin`.
public struct PingSettings: Codable, Equatable, Sendable {
    public static let timeoutRange: ClosedRange<Int> = 5...15
    public static let defaultTimeoutSec = 5
    public static let `default` = PingSettings()

    public var target: PingProbeTarget
    /// Budget of one cold URL-test attempt, seconds.
    public var timeoutSec: Int

    public init(target: PingProbeTarget = .gstatic, timeoutSec: Int = PingSettings.defaultTimeoutSec) {
        self.target = target
        self.timeoutSec = timeoutSec
    }

    /// Strict decode for the root CLI: unknown keys, an unknown target or a timeout outside
    /// `timeoutRange` are refused, never clamped silently.
    public static func parseStrict(_ data: Data) throws -> PingSettings {
        guard let obj = try? JSONValue.parse(data: data).objectValue else { throw SettingsError.invalidJSON }
        let allowed: Set<String> = ["target", "timeoutSec"]
        if let extra = obj.keys.first(where: { !allowed.contains($0) }) { throw SettingsError.unknownKey(extra) }
        guard let raw = obj["target"]?.stringValue, let target = PingProbeTarget(rawValue: raw) else {
            throw SettingsError.invalidTarget
        }
        guard let t = obj["timeoutSec"]?.intValue, timeoutRange.contains(Int(t)) else { throw SettingsError.invalidTimeout }
        return PingSettings(target: target, timeoutSec: Int(t))
    }

    public enum SettingsError: Error, Equatable, CustomStringConvertible {
        case invalidJSON, unknownKey(String), invalidTarget, invalidTimeout
        public var description: String {
            switch self {
            case .invalidJSON: return "ping settings must be a JSON object"
            case .unknownKey(let k): return "unknown ping setting '\(k)'"
            case .invalidTarget: return "ping target must be one of: \(PingProbeTarget.allCases.map(\.rawValue).joined(separator: ", "))"
            case .invalidTimeout: return "ping timeoutSec must be \(timeoutRange.lowerBound)...\(timeoutRange.upperBound)"
            }
        }
    }

    // MARK: - Time budgets
    //
    // Mirrors `XrayURLProber` (pinned equal by `PingSettingsBudgetTests`) so the app, the root
    // CLI and the worker agree on how long a ping may take for a chosen timeout.

    public static let urlTestBatchSize = 32
    public static let xrayStartupWait: TimeInterval = 2.0
    public static let coldAttempts = 2
    public static let warmProbeTimeout: TimeInterval = 2.5
    public static let maxWorkerBudget: TimeInterval = 120

    /// Upper bound of one URL test (cold attempts, then the warm request).
    public static func worstCaseProbe(timeout: TimeInterval) -> TimeInterval {
        Double(coldAttempts) * (timeout + 0.5) + warmProbeTimeout + 0.5
    }

    /// How long the probe worker may run for `xrayServers` URL-tested servers.
    public static func workerBudget(urlTestTimeout: TimeInterval, xrayServers: Int) -> TimeInterval {
        let batches = max(1, (xrayServers + urlTestBatchSize - 1) / urlTestBatchSize)
        return min(maxWorkerBudget, Double(batches) * (xrayStartupWait + worstCaseProbe(timeout: urlTestTimeout)) + 4.0)
    }

    /// How long the app waits for `server ping`: the worker budget plus DNS, launchctl and
    /// process start-up around it.
    public func cliTimeout(serverCount: Int) -> TimeInterval {
        Self.workerBudget(urlTestTimeout: TimeInterval(timeoutSec), xrayServers: serverCount) + 12
    }
}
