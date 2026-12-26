import Darwin
import Foundation

/// Reason why the captive-portal pause watcher decided to re-arm Nukero.
public enum PauseRearmReason: String, Equatable, Sendable {
    case timer
    case sleep
    case captiveSuccess = "captive_success"

    public var notificationMessage: String {
        switch self {
        case .captiveSuccess:
            return "Авторизация Wi-Fi подтверждена. Защита и Kill-Switch восстановлены."
        case .sleep:
            return "Обнаружен выход из сна. Защита и Kill-Switch восстановлены."
        case .timer:
            return "Время паузы Wi-Fi истекло. Защита и Kill-Switch снова активны."
        }
    }
}

/// Snapshot of the wall clock and accumulated Mach sleep time (`mach_continuous_time - mach_absolute_time`).
public struct PauseClockSample: Equatable, Sendable {
    public let wallUnix: TimeInterval
    public let sleepElapsedSec: TimeInterval

    public init(wallUnix: TimeInterval, sleepElapsedSec: TimeInterval) {
        self.wallUnix = wallUnix
        self.sleepElapsedSec = sleepElapsedSec
    }
}

/// Reads wall time and NTP-immune Mach sleep time on macOS (ADR 0002).
public enum MachSleepClock {
    private static let nanosPerTick: Double = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        let denom = info.denom == 0 ? UInt32(1) : info.denom
        return Double(info.numer) / Double(denom)
    }()

    public static func sample() -> PauseClockSample {
        let cont = mach_continuous_time()
        let abs = mach_absolute_time()
        let diffTicks = cont >= abs ? (cont - abs) : 0
        let nanos = Double(diffTicks) * nanosPerTick
        return PauseClockSample(
            wallUnix: Date().timeIntervalSince1970,
            sleepElapsedSec: nanos / 1_000_000_000.0
        )
    }
}

/// Active pause state read from `/var/run/nukero/pause_until` and `pause_token`.
public struct PauseSnapshot: Equatable, Sendable {
    public let pauseUntil: Int
    public let token: String

    public init(pauseUntil: Int, token: String) {
        self.pauseUntil = pauseUntil
        self.token = token
    }
}

/// Pure decision produced by `PauseWatcherState`.
public enum PauseAction: Equatable, Sendable {
    /// No active pause — the daemon may disarm its pause timer.
    case idle
    /// Keep polling after `interval` seconds. If `probeCaptive` is true, run the captive portal probe first.
    case wait(interval: TimeInterval, probeCaptive: Bool)
    /// Re-arm Nukero immediately for `reason` while verifying `token` has not changed.
    case rearm(reason: PauseRearmReason, token: String)
}

/// Pure value state machine for captive-portal pause monitoring (ADR 0002).
///
/// Holds no clocks, files, or sockets so every edge case (NTP jumps, sleep, double captive Success,
/// token extension) is deterministically testable with virtual clocks.
public struct PauseWatcherState: Equatable, Sendable {
    public static let sleepThresholdSec: TimeInterval = 10.0
    public static let normalPollInterval: TimeInterval = 3.0
    public static let fastPollInterval: TimeInterval = 2.0
    public static let requiredConsecutiveSuccess = 2

    public private(set) var trackedToken: String?
    public private(set) var lastSleepElapsedSec: TimeInterval?
    public private(set) var consecutiveSuccess: Int = 0

    public init() {}

    public mutating func reset() {
        trackedToken = nil
        lastSleepElapsedSec = nil
        consecutiveSuccess = 0
    }

    public mutating func noteTokenChanged(_ newToken: String, sleepElapsedSec: TimeInterval? = nil) {
        trackedToken = newToken
        consecutiveSuccess = 0
        if let sleepElapsedSec {
            lastSleepElapsedSec = sleepElapsedSec
        }
    }

    /// Evaluates one tick before performing network I/O.
    public mutating func evaluate(
        snapshot: PauseSnapshot?,
        clock: PauseClockSample,
        wokeFromPowerEvent: Bool = false
    ) -> PauseAction {
        guard let snapshot, !snapshot.token.isEmpty else {
            reset()
            return .idle
        }

        if trackedToken != snapshot.token {
            // New or extended pause: anchor sleep baseline now and reset captive streak.
            trackedToken = snapshot.token
            lastSleepElapsedSec = clock.sleepElapsedSec
            consecutiveSuccess = 0
            if clock.wallUnix >= TimeInterval(snapshot.pauseUntil) {
                return .rearm(reason: .timer, token: snapshot.token)
            }
            if wokeFromPowerEvent {
                return .rearm(reason: .sleep, token: snapshot.token)
            }
            return .wait(interval: Self.normalPollInterval, probeCaptive: true)
        }

        let prevSleep = lastSleepElapsedSec ?? clock.sleepElapsedSec
        let sleepDelta = clock.sleepElapsedSec - prevSleep
        lastSleepElapsedSec = clock.sleepElapsedSec

        if wokeFromPowerEvent || sleepDelta > Self.sleepThresholdSec {
            return .rearm(reason: .sleep, token: snapshot.token)
        }
        if clock.wallUnix >= TimeInterval(snapshot.pauseUntil) {
            return .rearm(reason: .timer, token: snapshot.token)
        }
        return .wait(
            interval: consecutiveSuccess > 0 ? Self.fastPollInterval : Self.normalPollInterval,
            probeCaptive: true
        )
    }

    /// Incorporates the result of a direct `captive.apple.com` probe.
    public mutating func recordCaptiveProbeResult(_ success: Bool, snapshot: PauseSnapshot?) -> PauseAction {
        guard let snapshot, !snapshot.token.isEmpty else {
            reset()
            return .idle
        }
        if trackedToken != snapshot.token {
            noteTokenChanged(snapshot.token)
            return .wait(interval: Self.fastPollInterval, probeCaptive: false)
        }
        if success {
            consecutiveSuccess += 1
            if consecutiveSuccess >= Self.requiredConsecutiveSuccess {
                return .rearm(reason: .captiveSuccess, token: snapshot.token)
            }
            return .wait(interval: Self.fastPollInterval, probeCaptive: false)
        } else {
            consecutiveSuccess = 0
            return .wait(interval: Self.normalPollInterval, probeCaptive: false)
        }
    }
}

/// System boundary for `NetWatchPauseWatcher`. Implemented by `NukeroNetWatch` and faked in tests.
public protocol PauseWatcherHost: AnyObject {
    func readPauseSnapshot() -> PauseSnapshot?
    func clockSample() -> PauseClockSample
    func probeCaptivePortalSuccess(timeout: TimeInterval) -> Bool
    /// Turns protection on in process (ADR 0003) if `expectedToken` still owns the pause; `0` = success.
    func runRearmOn(expectedToken: String, timeout: TimeInterval) -> Int32
    /// Clears `pause_until` and `pause_token` under `StateLock` if `expectedToken` still matches.
    func clearPauseFilesAfterFailure(expectedToken: String)
    func notify(title: String, message: String)
    func sleep(_ seconds: TimeInterval)
    func log(_ message: String)
}

/// Runs `PauseWatcherState` decisions against a `PauseWatcherHost` (mirrors `NetWatchFailover`).
public final class NetWatchPauseWatcher {
    public static let maxRearmAttempts = 3
    public static let retryDelaySec: TimeInterval = 5.0
    public static let captiveProbeTimeoutSec: TimeInterval = 2.5

    private unowned let host: PauseWatcherHost
    public private(set) var state = PauseWatcherState()

    public init(host: PauseWatcherHost) {
        self.host = host
    }

    /// Executes one tick on the daemon's serial queue.
    /// Returns the delay (seconds) until the next tick, or `nil` when no pause is active and the timer may stop.
    public func tick(wokeFromPowerEvent: Bool = false) -> TimeInterval? {
        let snapshot = host.readPauseSnapshot()
        let clock = host.clockSample()
        var action = state.evaluate(snapshot: snapshot, clock: clock, wokeFromPowerEvent: wokeFromPowerEvent)

        if case .wait(_, let shouldProbe) = action, shouldProbe {
            let probeOK = host.probeCaptivePortalSuccess(timeout: Self.captiveProbeTimeoutSec)
            action = state.recordCaptiveProbeResult(probeOK, snapshot: host.readPauseSnapshot())
        }

        switch action {
        case .idle:
            return nil
        case .wait(let interval, _):
            return interval
        case .rearm(let reason, let token):
            return handleRearm(reason: reason, token: token)
        }
    }

    private func handleRearm(reason: PauseRearmReason, token: String) -> TimeInterval? {
        var lastExit: Int32 = 1

        for attempt in 0..<Self.maxRearmAttempts {
            guard let latest = host.readPauseSnapshot() else {
                state.reset()
                return nil
            }
            if latest.token != token {
                state.noteTokenChanged(latest.token, sleepElapsedSec: host.clockSample().sleepElapsedSec)
                return PauseWatcherState.fastPollInterval
            }

            host.log("PauseWatcher: re-arming protection (reason=\(reason.rawValue), attempt=\(attempt + 1)/\(Self.maxRearmAttempts))")
            lastExit = host.runRearmOn(expectedToken: token, timeout: 45.0)
            if lastExit == 0 {
                state.reset()
                host.notify(title: "🛡️ Nukero", message: reason.notificationMessage)
                return nil
            }
            if attempt < Self.maxRearmAttempts - 1 {
                host.sleep(Self.retryDelaySec)
            }
        }

        guard let latest = host.readPauseSnapshot() else {
            state.reset()
            return nil
        }
        if latest.token != token {
            state.noteTokenChanged(latest.token, sleepElapsedSec: host.clockSample().sleepElapsedSec)
            return PauseWatcherState.fastPollInterval
        }

        host.clearPauseFilesAfterFailure(expectedToken: token)
        host.log("PauseWatcher: failed to re-arm protection after \(Self.maxRearmAttempts) attempts (rc=\(lastExit))")
        host.notify(
            title: "🛡️ Nukero",
            message: "Не удалось автоматически восстановить защиту после паузы Wi-Fi."
        )
        state.reset()
        return nil
    }
}
