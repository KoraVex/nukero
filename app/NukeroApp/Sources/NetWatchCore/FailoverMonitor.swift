import Foundation

/// Timing of automatic failover. Defaults are tuned for the case it exists for: after waking on a
/// mobile hotspot AmneziaWG's UDP stays silent for 33–60 s while Xray over TCP to the same server
/// answers within ≈3 s, so an outage is confirmed after ≈15 s and the switch lands well before that.
public struct FailoverPolicy: Equatable {
    /// Probe cadence while the tunnel answers.
    public var healthyProbeInterval: TimeInterval = 20
    /// Continuous healthy duration before backing off to `steadyHealthyProbeInterval`.
    public var steadyHealthyThreshold: TimeInterval = 300
    /// Probe cadence after `steadyHealthyThreshold` of uninterrupted healthy probes.
    public var steadyHealthyProbeInterval: TimeInterval = 45
    /// Probe cadence during steady healthy state when macOS Low Power Mode is active.
    public var lowPowerHealthyProbeInterval: TimeInterval = 60
    /// Probe cadence once a probe failed (an outage is being confirmed).
    public var degradedProbeInterval: TimeInterval = 5
    /// Re-check cadence while failover is off, protection is off or paused.
    public var idleCheckInterval: TimeInterval = 30
    /// First probe after a wake or an IPv4 change (lets the wake recovery and sync run first).
    public var networkEventProbeDelay: TimeInterval = 5
    /// An outage needs failures spanning at least this long...
    public var failureWindow: TimeInterval = 15
    /// ...and at least this many failed probes in a row.
    public var minConsecutiveFailures = 3
    /// Waits after a cycle found no working server; the last step repeats.
    public var cooldownSteps: [TimeInterval] = [60, 120, 300]
    /// Servers tried in one failover cycle.
    public var maxCandidatesPerCycle = 3
    /// Probes after an activation before it counts as failed, `verifyInterval` apart.
    public var verifyAttempts = 3
    public var verifyInterval: TimeInterval = 3
    /// Uninterrupted healthy time on a fallback server before the preferred one is first checked.
    /// Every switch drops all connections, and on a flaky uplink (a phone hotspot) the preferred
    /// AmneziaWG server is exactly the one that recovers slowest: a short dwell made the tunnel
    /// bounce between servers every few minutes. A failed probe or a network change restarts it.
    public var failbackMinDwell: TimeInterval = 900
    /// Gap between the reachability checks that confirm the preferred server.
    public var failbackConfirmInterval: TimeInterval = 120
    /// Reachable checks in a row needed before switching back.
    public var failbackConfirmations = 3
    /// Gap after the preferred server was unreachable; doubles after a failed failback.
    public var failbackInterval: TimeInterval = 300
    public var failbackMaxInterval: TimeInterval = 3600
    /// A failback that stays healthy this long resets the doubled interval.
    public var failbackStabilityWindow: TimeInterval = 900

    public init() {}
}

/// What the monitor needs to know about the system on each step.
public struct FailoverContext: Equatable {
    /// The owner's setting (`/var/db/nukero/failover.json`).
    public var enabled: Bool
    /// `desired_state == on`, no captive pause, the CLI is installed.
    public var protectionWanted: Bool
    /// The system has a primary IPv4 interface; without one a dead tunnel is expected.
    public var hasNetwork: Bool
    public var activeServerId: String?
    /// Where failback returns: the owner's last pick (the active server when none is recorded).
    public var preferredServerId: String?
    public var serverCount: Int
    /// Engine of the active server (`xray` or `awg`).
    public var engine: String?
    /// True when macOS Low Power Mode is enabled.
    public var isLowPowerMode: Bool
    /// The owner's automatic failback setting (`failover.json` `failback`): off keeps the
    /// fallback server until someone switches by hand.
    public var failbackEnabled: Bool
    /// `generation` of `failover.json` (every settings write bumps it).
    public var settingsGeneration: Int
    /// `desired_state == on`, kept apart from `protectionWanted` so the CLI can compare each field.
    public var desiredStateOn: Bool
    public var captivePauseActive: Bool

    public init(enabled: Bool, protectionWanted: Bool, hasNetwork: Bool, activeServerId: String?,
                preferredServerId: String?, serverCount: Int, engine: String?, isLowPowerMode: Bool = false,
                failbackEnabled: Bool = true, settingsGeneration: Int = 0,
                desiredStateOn: Bool = true, captivePauseActive: Bool = false) {
        self.settingsGeneration = settingsGeneration
        self.desiredStateOn = desiredStateOn
        self.captivePauseActive = captivePauseActive
        self.enabled = enabled
        self.protectionWanted = protectionWanted
        self.hasNetwork = hasNetwork
        self.activeServerId = activeServerId
        self.preferredServerId = preferredServerId
        self.serverCount = serverCount
        self.engine = engine
        self.isLowPowerMode = isLowPowerMode
        self.failbackEnabled = failbackEnabled
    }

    /// Failback has somewhere to go: the active server is not the preferred one.
    var failbackTarget: String? {
        guard failbackEnabled, serverCount > 1, let preferred = preferredServerId, let active = activeServerId,
              preferred != active else { return nil }
        return preferred
    }
}

/// Phase names shared with `nukero status --json`.
public enum FailoverPhase: String, Equatable {
    case idle, healthy, degraded, repairing, switching, cooldown
}

public enum FailoverDecision: Equatable {
    case none
    /// The outage is confirmed: repair, then fail over unless the repair brought the tunnel back.
    case repairThenFailover
    /// The tunnel is healthy on a fallback and the preferred server is due for a check.
    case checkFailback(preferredId: String)
}

public struct FailoverSwitch: Equatable {
    public enum Reason: String { case failover, failback }
    public var reason: Reason
    public var at: Date
    public var fromServerId: String?
    public var toServerId: String
}

/// One entry of `nukero server ping --json`.
public struct ServerPingEntry: Decodable, Equatable {
    public var id: String
    public var reachable: Bool
    public var latencyMs: Int?
    public var engine: String?

    public init(id: String, reachable: Bool, latencyMs: Int?, engine: String?) {
        self.id = id
        self.reachable = reachable
        self.latencyMs = latencyMs
        self.engine = engine
    }
}

/// Failover decisions as a value with no clock, files or processes of its own.
///
/// The netwatch daemon confines one instance to its serial queue: it reports every tunnel probe
/// with `record(...)`, performs what the returned decision asks for, and reports the outcome back.
public struct FailoverMonitor {
    public let policy: FailoverPolicy

    public private(set) var phase: FailoverPhase = .idle
    public private(set) var consecutiveFailures = 0
    public private(set) var cooldownUntil: Date?
    public private(set) var lastProbeOk: Bool?
    public private(set) var lastProbeAt: Date?
    public private(set) var healthySince: Date?
    private var lastLowPowerMode = false
    public private(set) var latencyMs: Int?
    public private(set) var nextFailbackAt: Date?
    public private(set) var lastSwitch: FailoverSwitch?

    private var firstFailureAt: Date?
    private var cooldownLevel = 0
    private var failbackTarget: String?
    private var failbackConfirmed = 0
    /// Grows after each failed failback and survives flapping; reset only by a stable failback.
    private(set) var failbackBackoff: TimeInterval

    public init(policy: FailoverPolicy = FailoverPolicy()) {
        self.policy = policy
        self.failbackBackoff = policy.failbackInterval
    }

    /// A wake or an IPv4 change: failures seen on the old path say nothing about the new one, and a
    /// cooldown that was waiting for the network to change has its answer.
    /// A failback check waits for a fresh dwell on the new path: the preferred server's last
    /// confirmations were taken on a network that is gone.
    public mutating func networkChanged(now: Date) {
        postponeFailback(now: now)
        resetOutage()
        clearCooldown()
        healthySince = nil
        if phase == .cooldown || phase == .degraded {
            phase = .healthy
        }
    }

    /// Failover is off, protection is off or paused: forget everything but the last switch.
    public mutating func suspend() {
        resetOutage()
        clearCooldown()
        clearFailback()
        healthySince = nil
        lastProbeOk = nil
        lastProbeAt = nil
        latencyMs = nil
        phase = .idle
    }

    /// Reports one tunnel probe that ran from `startedAt` to `now` and returns what to do next.
    public mutating func record(probeOk: Bool, latencyMs: Int?, startedAt: Date, now: Date,
                                context: FailoverContext) -> FailoverDecision {
        lastLowPowerMode = context.isLowPowerMode
        guard context.enabled, context.protectionWanted else {
            suspend()
            return .none
        }
        lastProbeOk = probeOk
        lastProbeAt = now
        self.latencyMs = probeOk ? latencyMs : nil
        trackFailbackTarget(context, now: now)

        if probeOk {
            resetOutage()
            clearCooldown()
            if healthySince == nil {
                healthySince = now
            }
            phase = .healthy
            if failbackTarget == nil, let last = lastSwitch, last.reason == .failback,
               now.timeIntervalSince(last.at) >= policy.failbackStabilityWindow {
                failbackBackoff = policy.failbackInterval
            }
            if let target = failbackTarget, let due = nextFailbackAt, now >= due {
                return .checkFailback(preferredId: target)
            }
            return .none
        }

        healthySince = nil
        // Not stable yet: a failback needs a full dwell of healthy probes on the fallback.
        postponeFailback(now: now)
        guard context.hasNetwork else {
            // No network at all: nothing to fail over to, and the outage clock restarts on return.
            resetOutage()
            phase = .idle
            return .none
        }
        consecutiveFailures += 1
        if firstFailureAt == nil {
            firstFailureAt = startedAt
        }
        if let until = cooldownUntil, now < until {
            phase = .cooldown
            return .none
        }
        phase = .degraded
        if consecutiveFailures >= policy.minConsecutiveFailures, let first = firstFailureAt,
           now.timeIntervalSince(first) >= policy.failureWindow {
            return .repairThenFailover
        }
        return .none
    }

    public mutating func beginRepair() { phase = .repairing }
    public mutating func beginSwitching() { phase = .switching }

    /// The repair step (daemon restart, PF re-sync) brought the tunnel back.
    public mutating func repairSucceeded() {
        resetOutage()
        phase = .healthy
    }

    /// Someone else switched servers mid-cycle (the app, a person): their choice wins and the
    /// outage is judged afresh on the new server.
    public mutating func abandonOutage() {
        resetOutage()
        phase = .degraded
    }

    /// End of a failover cycle: `to` is the server that now answers, `nil` when none did.
    public mutating func failoverFinished(to: String?, from: String?, now: Date) {
        resetOutage()
        guard let to else {
            let steps = policy.cooldownSteps.isEmpty ? [60] : policy.cooldownSteps
            cooldownUntil = now.addingTimeInterval(steps[min(cooldownLevel, steps.count - 1)])
            cooldownLevel += 1
            phase = .cooldown
            return
        }
        if let last = lastSwitch, last.reason == .failback,
           now.timeIntervalSince(last.at) < policy.failbackStabilityWindow {
            // The preferred server failed soon after we returned to it: wait longer next time.
            failbackBackoff = min(failbackBackoff * 2, policy.failbackMaxInterval)
        }
        lastSwitch = FailoverSwitch(reason: .failover, at: now, fromServerId: from, toServerId: to)
        clearCooldown()
        phase = .healthy
    }

    /// Reports one reachability check of the preferred server. Returns `true` when it is
    /// confirmed and the switch back should happen now.
    public mutating func failbackProbe(reachable: Bool, now: Date) -> Bool {
        if reachable {
            failbackConfirmed += 1
            if failbackConfirmed >= policy.failbackConfirmations {
                return true
            }
            nextFailbackAt = now.addingTimeInterval(policy.failbackConfirmInterval)
        } else {
            failbackConfirmed = 0
            nextFailbackAt = now.addingTimeInterval(failbackBackoff)
        }
        return false
    }

    /// End of a failback attempt. On failure the daemon has returned to `from`.
    public mutating func failbackFinished(success: Bool, from: String?, to: String, now: Date) {
        failbackConfirmed = 0
        if success {
            lastSwitch = FailoverSwitch(reason: .failback, at: now, fromServerId: from, toServerId: to)
            clearFailback()
        } else {
            failbackBackoff = min(failbackBackoff * 2, policy.failbackMaxInterval)
            nextFailbackAt = now.addingTimeInterval(failbackBackoff)
        }
        phase = .healthy
    }

    /// Seconds until the next probe should start, measured from the start of the last one.
    public func probeInterval(now: Date? = nil, isLowPowerMode: Bool? = nil) -> TimeInterval {
        switch phase {
        case .idle:
            return lastProbeAt == nil ? policy.idleCheckInterval : policy.healthyProbeInterval
        case .healthy:
            if let since = healthySince,
               let refNow = now ?? lastProbeAt,
               refNow.timeIntervalSince(since) >= policy.steadyHealthyThreshold {
                let lowPower = isLowPowerMode ?? lastLowPowerMode
                return lowPower ? policy.lowPowerHealthyProbeInterval : policy.steadyHealthyProbeInterval
            }
            return policy.healthyProbeInterval
        case .cooldown:
            return policy.healthyProbeInterval
        case .degraded, .repairing, .switching:
            return policy.degradedProbeInterval
        }
    }

    /// Reachable servers other than the active one and the `excluded` ones. With the owner's `order`,
    /// listed servers come first in that order and the rest follow by the automatic rule; without it
    /// (`nil`) the automatic rule alone: the other engine first (an AmneziaWG outage is usually UDP
    /// being dropped, which Xray over TCP survives), then by latency.
    public static func candidates(_ entries: [ServerPingEntry], activeId: String?, failedEngine: String?,
                                  excluding excluded: Set<String> = [],
                                  order: [String]? = nil) -> [ServerPingEntry] {
        var rank: [String: Int] = [:]
        for (index, id) in (order ?? []).enumerated() where rank[id] == nil {
            rank[id] = index
        }
        return entries
            .filter { $0.reachable && $0.id != activeId && !excluded.contains($0.id) }
            .sorted { a, b in
                switch (rank[a.id], rank[b.id]) {
                case let (ra?, rb?): return ra < rb
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): break
                }
                let aOther = failedEngine != nil && a.engine != failedEngine
                let bOther = failedEngine != nil && b.engine != failedEngine
                if aOther != bOther { return aOther }
                let la = a.latencyMs ?? Int.max
                let lb = b.latencyMs ?? Int.max
                if la != lb { return la < lb }
                return a.id < b.id
            }
    }

    // MARK: - Private

    private mutating func trackFailbackTarget(_ context: FailoverContext, now: Date) {
        guard let target = context.failbackTarget else {
            clearFailback()
            return
        }
        if failbackTarget != target {
            failbackTarget = target
            failbackConfirmed = 0
            nextFailbackAt = now.addingTimeInterval(max(policy.failbackMinDwell, failbackBackoff))
        }
    }

    /// Restarts the dwell before the next failback check and drops partial confirmations.
    private mutating func postponeFailback(now: Date) {
        guard failbackTarget != nil else { return }
        failbackConfirmed = 0
        let earliest = now.addingTimeInterval(policy.failbackMinDwell)
        if let due = nextFailbackAt, due > earliest { return }
        nextFailbackAt = earliest
    }

    private mutating func resetOutage() {
        consecutiveFailures = 0
        firstFailureAt = nil
    }

    private mutating func clearCooldown() {
        cooldownUntil = nil
        cooldownLevel = 0
    }

    private mutating func clearFailback() {
        failbackTarget = nil
        failbackConfirmed = 0
        nextFailbackAt = nil
    }
}
