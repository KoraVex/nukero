import Foundation
import NukeroSchema

public struct TunnelProbeResult: Equatable {
    public var ok: Bool
    public var latencyMs: Int?

    public init(ok: Bool, latencyMs: Int?) {
        self.ok = ok
        self.latencyMs = latencyMs
    }
}

public struct CLIResult: Equatable {
    public var status: Int32
    public var stdout: Data

    public init(status: Int32, stdout: Data) {
        self.status = status
        self.stdout = stdout
    }

    public var succeeded: Bool { status == 0 }
}

/// What automatic failover reads from and does to the system, on top of `NetWatchHost`.
public protocol FailoverHost: NetWatchHost {
    var now: Date { get }
    func sleep(_ seconds: TimeInterval)
    /// `/var/db/nukero/failover.json` says enabled (missing or malformed: enabled).
    var isFailoverEnabled: Bool { get }
    /// `failover.json` allows automatic failback (missing or malformed: allowed).
    var isFailbackEnabled: Bool { get }
    /// `State:/Network/Global/IPv4` names a primary interface.
    var hasPrimaryNetwork: Bool { get }
    /// One HTTPS request through the engine's HTTP inbound `127.0.0.1:18089`.
    func probeTunnel() -> TunnelProbeResult
    /// Runs `/usr/local/bin/nukero <args>` with optional stdin and returns its stdout.
    func runCLICapturing(_ args: [String], stdin: Data?, timeout: TimeInterval) -> CLIResult
    /// Atomically replaces `/var/run/nukero/failover_state.json` (0644).
    func publishFailoverState(_ data: Data)
    /// True when macOS Low Power Mode is active.
    var isLowPowerMode: Bool { get }
    /// `generation` of `failover.json`.
    var failoverSettingsGeneration: Int { get }
    /// Owner's backup priority from `failover.json` (`nil` = automatic order).
    var failoverBackupOrder: [String]? { get }
    /// Servers `failover.json` excludes from automatic failover.
    var failoverExcludedServers: [String] { get }
    /// Optional targeted reachability check for a single server (used by failback to avoid pinging all servers).
    /// Returning `nil` falls back to `runCLICapturing(["server", "ping", "--json"], ...)`.
    func pingSingleServer(_ id: String) -> Bool?
    /// Optional single-read snapshot of `failover.json` to avoid 3–5 separate file reads per tick.
    func failoverSettingsSnapshot() -> FailoverSettings.SettingsSnapshot?
}

public extension FailoverHost {
    var isLowPowerMode: Bool { false }
    var failoverSettingsGeneration: Int { 0 }
    var failoverBackupOrder: [String]? { nil }
    var failoverExcludedServers: [String] { [] }
    func pingSingleServer(_ id: String) -> Bool? { nil }
    func failoverSettingsSnapshot() -> FailoverSettings.SettingsSnapshot? { nil }
}

/// Fields of the 0644 `active_server.json` that failover uses.
struct ActiveServerMetadata: Decodable {
    var activeServerId: String?
    var preferredServerId: String?
    var serverCount: Int?
    var engine: String?

    private static let decoder = JSONDecoder()

    static func parse(_ data: Data?) -> ActiveServerMetadata {
        guard let data, let meta = try? decoder.decode(ActiveServerMetadata.self, from: data) else {
            return ActiveServerMetadata()
        }
        return meta
    }
}

/// Automatic server failover inside nukero-netwatch: probes the tunnel, repairs, switches to a
/// working server (another engine first) and returns to the preferred one once it answers again.
///
/// Runs only on the daemon's serial queue; every call blocks until its commands finish.
public final class NetWatchFailover {
    public private(set) var monitor: FailoverMonitor
    private let host: FailoverHost
    /// The last monitoring state written to the log, so each transition is logged exactly once.
    private var loggedState: String?
    /// Last idle signature published to `failover_state.json` so idle ticks don't rewrite the file every 30 s.
    private var lastIdlePublishSignature: String?
    /// Last steady-state `.healthy` publish timestamp + signature to coalesce identical healthy writes.
    private var lastHealthyPublish: (at: Date, sig: String)?
    private static let healthyPublishInterval: TimeInterval = 180
    private static let pingDecoder = JSONDecoder()

    public init(host: FailoverHost, policy: FailoverPolicy = FailoverPolicy()) {
        self.host = host
        self.monitor = FailoverMonitor(policy: policy)
    }

    /// A wake or an IPv4 change. Returns the delay before the next probe.
    public func networkChanged() -> TimeInterval {
        monitor.networkChanged(now: host.now)
        return monitor.policy.networkEventProbeDelay
    }

    /// One monitoring step. Returns the delay until the next one.
    public func tick() -> TimeInterval {
        let started = host.now
        let context = readContext()
        guard context.enabled, context.protectionWanted else {
            logState("idle (\(context.enabled ? "protection off or paused" : "disabled"))")
            monitor.suspend()
            lastHealthyPublish = nil
            let idleSig = "\(monitor.phase.rawValue)|\(context.activeServerId ?? "")|\(context.preferredServerId ?? "")"
            if lastIdlePublishSignature != idleSig {
                lastIdlePublishSignature = idleSig
                publish(context)
            }
            return monitor.policy.idleCheckInterval
        }
        lastIdlePublishSignature = nil
        logState("monitoring the tunnel")

        let probe = host.probeTunnel()
        let decision = monitor.record(probeOk: probe.ok, latencyMs: probe.latencyMs,
                                      startedAt: started, now: host.now, context: context)
        switch decision {
        case .none:
            let now = host.now
            if monitor.phase == .healthy, monitor.lastProbeOk == true {
                let sig = "\(context.activeServerId ?? "")|\(context.preferredServerId ?? "")|\(context.settingsGeneration)|\(context.failbackEnabled)"
                if let last = lastHealthyPublish,
                   last.sig == sig,
                   now.timeIntervalSince(last.at) < Self.healthyPublishInterval {
                    break
                }
                lastHealthyPublish = (now, sig)
            } else {
                lastHealthyPublish = nil
            }
            publish(context)
        case .repairThenFailover:
            lastHealthyPublish = nil
            handleOutage(context)
            publish(readContext())
        case .checkFailback(let preferredId):
            lastHealthyPublish = nil
            handleFailback(preferredId: preferredId, context: context)
            publish(readContext())
        }
        let elapsed = host.now.timeIntervalSince(started)
        return max(1, monitor.probeInterval() - elapsed)
    }

    private func logState(_ state: String) {
        guard state != loggedState else { return }
        loggedState = state
        host.log("Failover: \(state)")
    }

    // MARK: - Outage

    private func handleOutage(_ context: FailoverContext) {
        monitor.beginRepair()
        publish(context)
        host.log("Failover: tunnel probe failing (\(monitor.consecutiveFailures) in a row), repairing")
        if repair(context), verifyTunnel() {
            host.log("Failover: repair restored the tunnel")
            monitor.repairSucceeded()
            return
        }
        guard context.serverCount > 1 else {
            host.log("Failover: no other server profile; kill-switch stays armed")
            monitor.failoverFinished(to: nil, from: context.activeServerId, now: host.now)
            return
        }
        performFailover(context)
    }

    /// Restarts dead daemons and re-syncs the relay IP into PF. Returns `true` when it changed
    /// something, so a new probe can tell whether that was the fault.
    private func repair(_ context: FailoverContext) -> Bool {
        var changed = false
        for label in NetWatchRecovery.managedDaemons(activeServerMetadata: host.activeServerMetadata)
        where !host.isDaemonRunning(label) {
            host.log("Failover: \(label) is not running, restarting")
            host.kickstart(label)
            changed = true
        }
        let sync = host.runCLICapturing(["server", "sync-pf"], stdin: nil, timeout: 25)
        if sync.succeeded,
           let object = try? JSONSerialization.jsonObject(with: sync.stdout) as? [String: Any],
           (object["ipsChanged"] as? Bool) == true || (object["engineRestarted"] as? Bool) == true {
            host.log("Failover: relay address re-synced into PF")
            changed = true
        }
        return changed
    }

    private func performFailover(_ context: FailoverContext) {
        monitor.beginSwitching()
        publish(context)
        let failedId = context.activeServerId
        // The owner's order and exclusions are re-read every cycle, so a change applies to the next outage.
        let settings = host.failoverSettingsSnapshot()
        let excluded = settings?.excluded ?? host.failoverExcludedServers
        let order = settings == nil ? host.failoverBackupOrder : settings?.order
        let candidates = FailoverMonitor.candidates(
            pingServers(), activeId: failedId, failedEngine: context.engine,
            excluding: Set(excluded), order: order
        )
        // What this cycle was decided on. Only our own successful activations move it (active server id);
        // nothing is re-read into it, so a change made by someone else during a ping or verify stays visible.
        var expected = context
        for candidate in candidates.prefix(monitor.policy.maxCandidatesPerCycle) {
            host.log("Failover: switching \(context.engine ?? "?") -> \(candidate.engine ?? "?") "
                     + "(\(candidate.latencyMs.map { "\($0) ms" } ?? "no RTT"))")
            switch activate(candidate.id, origin: "failover", expected: expected) {
            case .stale:
                monitor.abandonOutage()
                return
            case .done:
                expected.activeServerId = candidate.id
                if verifyTunnel() {
                    host.log("Failover: tunnel restored on the new server")
                    monitor.failoverFinished(to: candidate.id, from: failedId, now: host.now)
                    return
                }
            case .failed:
                break
            }
            host.log("Failover: candidate did not restore the tunnel")
        }
        host.log(candidates.isEmpty
                 ? "Failover: no reachable server; kill-switch stays armed, retrying later"
                 : "Failover: no candidate restored the tunnel; kill-switch stays armed, retrying later")
        monitor.failoverFinished(to: nil, from: failedId, now: host.now)
    }

    // MARK: - Failback

    private func handleFailback(preferredId: String, context: FailoverContext) {
        let reachable = host.pingSingleServer(preferredId)
            ?? (pingServers().first(where: { $0.id == preferredId })?.reachable ?? false)
        guard monitor.failbackProbe(reachable: reachable, now: host.now) else {
            if reachable {
                host.log("Failover: preferred server answers, confirming before switching back")
            }
            return
        }
        let from = context.activeServerId
        monitor.beginSwitching()
        publish(context)
        host.log("Failover: switching back to the preferred server")
        var expected = context
        switch activate(preferredId, origin: "failback", expected: expected) {
        case .stale:
            monitor.abandonOutage()
            return
        case .done:
            expected.activeServerId = preferredId
            if verifyTunnel() {
                host.log("Failover: back on the preferred server")
                monitor.failbackFinished(success: true, from: from, to: preferredId, now: host.now)
                return
            }
            host.log("Failover: preferred server did not restore the tunnel, returning")
            if let from {
                _ = activate(from, origin: "failover", expected: expected)
            }
        case .failed:
            host.log("Failover: preferred server could not be activated")
        }
        monitor.failbackFinished(success: false, from: from, to: preferredId, now: host.now)
    }

    // MARK: - Commands

    private enum ActivationOutcome { case done, failed, stale }

    /// Switches only if the state the decision was made on still holds: checked here right before the
    /// call and again by the CLI under `StateLock` (the request carries `expect`). A stale decision
    /// changes nothing. No lock is held while pinging or verifying.
    private func activate(_ serverId: String, origin: String, expected: FailoverContext) -> ActivationOutcome {
        let fresh = readContext()
        if let field = Self.staleField(expected: expected, fresh: fresh) {
            host.log("Failover: \(field) changed meanwhile, standing down")
            return .stale
        }
        let expectation = ActivationExpectation(
            activeServerId: expected.activeServerId,
            preferredServerId: expected.preferredServerId,
            desiredStateOn: expected.desiredStateOn,
            captivePauseActive: expected.captivePauseActive,
            failoverEnabled: expected.enabled,
            settingsGeneration: expected.settingsGeneration
        )
        guard let expectData = try? JSONEncoder().encode(expectation),
              let expectObject = try? JSONSerialization.jsonObject(with: expectData),
              let payload = try? JSONSerialization.data(
                withJSONObject: ["id": serverId, "origin": origin, "expect": expectObject]
              ) else {
            return .failed
        }
        let result = host.runCLICapturing(["server", "activate", "--stdin"], stdin: payload, timeout: 45)
        if result.status == NetWatchFailover.staleExitCode {
            host.log("Failover: state changed before the switch could be applied, standing down")
            return .stale
        }
        return result.succeeded ? .done : .failed
    }

    /// Exit status `nukero server activate` uses for "the expected state no longer holds".
    public static let staleExitCode: Int32 = 3

    static func staleField(expected: FailoverContext, fresh: FailoverContext) -> String? {
        if !fresh.enabled || !fresh.protectionWanted { return "protection or failover setting" }
        if !fresh.hasNetwork { return "network" }
        if fresh.activeServerId != expected.activeServerId { return "active server" }
        if fresh.preferredServerId != expected.preferredServerId { return "preferred server" }
        if fresh.settingsGeneration != expected.settingsGeneration { return "failover settings" }
        return nil
    }

    private func pingServers() -> [ServerPingEntry] {
        let result = host.runCLICapturing(["server", "ping", "--json"], stdin: nil, timeout: 40)
        guard result.succeeded else { return [] }
        return (try? Self.pingDecoder.decode([ServerPingEntry].self, from: result.stdout)) ?? []
    }

    private func verifyTunnel() -> Bool {
        for attempt in 0..<max(1, monitor.policy.verifyAttempts) {
            if attempt > 0 {
                host.sleep(monitor.policy.verifyInterval)
            }
            if host.probeTunnel().ok {
                return true
            }
        }
        return false
    }

    // MARK: - State

    func readContext() -> FailoverContext {
        let desiredOn = host.isDesiredStateOn
        let captive = host.isCaptivePauseActive
        let snap = host.failoverSettingsSnapshot()
        let enabled = snap?.enabled ?? host.isFailoverEnabled
        let failbackEnabled = snap?.failback ?? host.isFailbackEnabled
        let generation = snap?.generation ?? host.failoverSettingsGeneration
        let protectionWanted = host.isCLIExecutable && desiredOn && !captive
        if !enabled || !protectionWanted {
            return FailoverContext(
                enabled: enabled,
                protectionWanted: protectionWanted,
                hasNetwork: false,
                activeServerId: nil,
                preferredServerId: nil,
                serverCount: 0,
                engine: nil,
                isLowPowerMode: false,
                failbackEnabled: failbackEnabled,
                settingsGeneration: generation,
                desiredStateOn: desiredOn,
                captivePauseActive: captive
            )
        }
        let meta = ActiveServerMetadata.parse(host.activeServerMetadata)
        return FailoverContext(
            enabled: enabled,
            protectionWanted: protectionWanted,
            hasNetwork: host.hasPrimaryNetwork,
            activeServerId: meta.activeServerId,
            preferredServerId: meta.preferredServerId ?? meta.activeServerId,
            serverCount: meta.serverCount ?? 0,
            engine: meta.engine,
            isLowPowerMode: host.isLowPowerMode,
            failbackEnabled: failbackEnabled,
            settingsGeneration: generation,
            desiredStateOn: desiredOn,
            captivePauseActive: captive
        )
    }

    private func publish(_ context: FailoverContext) {
        host.publishFailoverState(Self.encodeState(monitor, context: context, now: host.now))
    }

    /// Encodes `failover_state.json` read by `FailoverSettings`; timestamps are Unix seconds.
    static func encodeState(_ monitor: FailoverMonitor, context: FailoverContext, now: Date) -> Data {
        func unix(_ date: Date?) -> Any { date.map { Int($0.timeIntervalSince1970) } ?? NSNull() }
        var object: [String: Any] = [
            "phase": monitor.phase.rawValue,
            "updatedAt": Int(now.timeIntervalSince1970),
            "lastProbeOk": monitor.lastProbeOk.map { $0 as Any } ?? NSNull(),
            "lastProbeAt": unix(monitor.lastProbeAt),
            "latencyMs": monitor.latencyMs.map { $0 as Any } ?? NSNull(),
            "consecutiveFailures": monitor.consecutiveFailures,
            "cooldownUntil": unix(monitor.cooldownUntil),
            "nextFailbackAt": unix(monitor.nextFailbackAt),
            "activeServerId": context.activeServerId.map { $0 as Any } ?? NSNull(),
            "preferredServerId": context.preferredServerId.map { $0 as Any } ?? NSNull(),
        ]
        if let last = monitor.lastSwitch {
            object["lastSwitch"] = [
                "reason": last.reason.rawValue,
                "at": Int(last.at.timeIntervalSince1970),
                "fromServerId": last.fromServerId.map { $0 as Any } ?? NSNull(),
                "toServerId": last.toServerId,
            ] as [String: Any]
        } else {
            object["lastSwitch"] = NSNull()
        }
        return (try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])) ?? Data()
    }
}
