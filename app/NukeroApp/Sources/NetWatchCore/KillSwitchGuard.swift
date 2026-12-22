import Foundation

/// What the kernel says about the PF kill-switch (read-only, no lock).
public enum KillSwitchProbe: Equatable {
    case armed
    /// Disarmed; the text names what is missing (`pf-disabled`, `anchor-not-linked`, ...).
    case disarmed(String)
    /// `pfctl` failed or timed out; the text says which call.
    case unknown(String)
}

/// Result of one re-arm attempt, decided again under `StateLock`.
public enum KillSwitchRearm: Equatable {
    /// Already in force by the time the lock was taken.
    case armed
    /// Was disarmed (what was missing) and is in force again.
    case rearmed(String)
    /// `nukero off` or a captive pause won the race: protection is no longer wanted.
    case notWanted
    /// `pfctl` or the state lock could not be read; nothing changed.
    case unknown(String)
    case failed(String)
}

/// What the kill-switch guard reads from and does to the system.
public protocol KillSwitchGuardHost: AnyObject {
    var now: Date { get }
    /// `/var/db/nukero/desired_state` reads `on`.
    var isDesiredStateOn: Bool { get }
    /// `pause_token` or `pause_until` exists: the captive pause (or `resume-if-expired`) owns PF.
    var hasPauseState: Bool { get }
    func readKillSwitch() -> KillSwitchProbe
    func rearmKillSwitch() -> KillSwitchRearm
    func log(_ message: String)
    func notify(title: String, message: String)
    var isLowPowerMode: Bool { get }
}

public extension KillSwitchGuardHost {
    var isLowPowerMode: Bool { false }
}

public struct KillSwitchGuardPolicy: Equatable {
    /// Between checks while protection is off, paused, or the kill-switch is in force.
    public var checkInterval: TimeInterval = 15
    /// After consecutive failed re-arms; the last step repeats.
    public var failureBackoff: [TimeInterval] = [15, 30, 60, 120, 300]
    /// At most one "re-armed" notification per this window; later re-arms are only logged.
    public var rearmNoticeInterval: TimeInterval = 600

    public init() {}
}

/// Keeps the PF kill-switch in force inside nukero-netwatch while protection is wanted: something outside
/// Nukero (`pfctl -d`, another app's PF reload) can disarm it at runtime, and nothing else would notice
/// until the next `nukero on` or reboot.
///
/// The cheap checks run without a lock; the re-arm itself is decided again under `StateLock`
/// (`LifecycleController.ensureKillSwitchArmed`). Runs only on the daemon's serial queue.
public final class KillSwitchGuard {
    public let policy: KillSwitchGuardPolicy
    private let host: KillSwitchGuardHost
    public private(set) var consecutiveFailures = 0
    private var lastRearmNoticeAt: Date?
    private var loggedState: String?

    public init(host: KillSwitchGuardHost, policy: KillSwitchGuardPolicy = KillSwitchGuardPolicy()) {
        self.host = host
        self.policy = policy
    }

    /// One check. Returns the delay until the next one.
    public func tick() -> TimeInterval {
        let interval = policy.checkInterval
        guard host.isDesiredStateOn, !host.hasPauseState else {
            settle("idle (protection off or paused)")
            return interval
        }

        switch host.readKillSwitch() {
        case .armed:
            settle("in force")
            return interval
        case .unknown(let detail):
            logOnce("cannot read PF state (\(detail)), will retry")
            return interval
        case .disarmed(let missing):
            host.log("Kill-switch: disarmed while protection is on (\(missing)), re-arming")
            loggedState = nil
        }

        switch host.rearmKillSwitch() {
        case .armed:
            settle("in force")
            return interval
        case .notWanted:
            settle("idle (protection off or paused)")
            return interval
        case .unknown(let detail):
            logOnce("cannot re-check under the state lock (\(detail)), will retry")
            return interval
        case .rearmed(let missing):
            consecutiveFailures = 0
            loggedState = "in force"
            host.log("Kill-switch: re-armed (was missing: \(missing))")
            let now = host.now
            if lastRearmNoticeAt.map({ now.timeIntervalSince($0) >= policy.rearmNoticeInterval }) ?? true {
                lastRearmNoticeAt = now
                host.notify(
                    title: "🛡️ Nukero",
                    message: "Другая программа выключила блокировку трафика (PF). Nukero включил её снова."
                )
            }
            return interval
        case .failed(let detail):
            consecutiveFailures += 1
            loggedState = nil
            let delay = backoff()
            host.log("Kill-switch: re-arm failed (\(consecutiveFailures) in a row): \(detail); next try in \(Int(delay))s")
            if consecutiveFailures == 1 {
                host.notify(
                    title: "⚠️ Nukero",
                    message: "Блокировка трафика (PF) выключена, и вернуть её не удалось. Трафик может идти мимо VPN. Выключите и включите защиту."
                )
            }
            return delay
        }
    }

    private func backoff() -> TimeInterval {
        guard let last = policy.failureBackoff.last else { return policy.checkInterval }
        let index = consecutiveFailures - 1
        return index < policy.failureBackoff.count ? policy.failureBackoff[index] : last
    }

    /// A healthy or idle state: failures are over, and the state is logged once.
    private func settle(_ state: String) {
        consecutiveFailures = 0
        logOnce(state)
    }

    private func logOnce(_ state: String) {
        guard state != loggedState else { return }
        loggedState = state
        host.log("Kill-switch: \(state)")
    }
}
