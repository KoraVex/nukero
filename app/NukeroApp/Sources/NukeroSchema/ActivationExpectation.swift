import Foundation

/// The state an automatic server switch (failover / failback) was decided on. The activation request
/// carries it; the CLI re-reads the same fields under `StateLock` and changes nothing on any mismatch,
/// so a decision made before a slow ping or verify can never override a newer manual choice, a
/// stopped/paused protection or changed failover settings.
public struct ActivationExpectation: Codable, Equatable, Sendable {
    public var activeServerId: String?
    public var preferredServerId: String?
    /// `desired_state == on` (file text `on`).
    public var desiredStateOn: Bool
    /// Captive pause token present or `pause_until` in the future.
    public var captivePauseActive: Bool
    public var failoverEnabled: Bool
    /// `generation` of `failover.json`: bumped on every write, so off→on is still a change.
    public var settingsGeneration: Int

    public init(activeServerId: String?, preferredServerId: String?, desiredStateOn: Bool,
                captivePauseActive: Bool, failoverEnabled: Bool, settingsGeneration: Int) {
        self.activeServerId = activeServerId
        self.preferredServerId = preferredServerId
        self.desiredStateOn = desiredStateOn
        self.captivePauseActive = captivePauseActive
        self.failoverEnabled = failoverEnabled
        self.settingsGeneration = settingsGeneration
    }

    /// Name of the first field that differs from `current`, or `nil` when they agree.
    public func mismatch(with current: ActivationExpectation) -> String? {
        if activeServerId != current.activeServerId { return "activeServerId" }
        if preferredServerId != current.preferredServerId { return "preferredServerId" }
        if desiredStateOn != current.desiredStateOn { return "desiredState" }
        if captivePauseActive != current.captivePauseActive { return "captivePause" }
        if failoverEnabled != current.failoverEnabled { return "failoverEnabled" }
        if settingsGeneration != current.settingsGeneration { return "settingsGeneration" }
        return nil
    }

    /// `generation` of `failover.json`; 0 when the file or the key is missing.
    public static func readSettingsGeneration(path: String) -> Int {
        guard let data = FileManager.default.contents(atPath: path),
              let parsed = try? JSONValue.parse(data: data),
              let obj = parsed.objectValue,
              case .int(let gen)? = obj["generation"] else { return 0 }
        return Int(gen)
    }
}
