import Foundation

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
    /// `/var/db/vpnguard/failover.json` says enabled (missing or malformed: enabled).
    var isFailoverEnabled: Bool { get }
    /// `failover.json` allows automatic failback (missing or malformed: allowed).
    var isFailbackEnabled: Bool { get }
    /// `State:/Network/Global/IPv4` names a primary interface.
    var hasPrimaryNetwork: Bool { get }
    /// One HTTPS request through the engine's HTTP inbound `127.0.0.1:18089`.
    func probeTunnel() -> TunnelProbeResult
    /// Runs `/usr/local/bin/vpnguard <args>` with optional stdin and returns its stdout.
    func runCLICapturing(_ args: [String], stdin: Data?, timeout: TimeInterval) -> CLIResult
    /// Atomically replaces `/var/run/vpnguard/failover_state.json` (0644).
    func publishFailoverState(_ data: Data)
    /// True when macOS Low Power Mode is active.
    var isLowPowerMode: Bool { get }
}

public extension FailoverHost {
    var isLowPowerMode: Bool { false }
}

/// Fields of the 0644 `active_server.json` that failover uses.
struct ActiveServerMetadata: Decodable {
    var activeServerId: String?
    var preferredServerId: String?
    var serverCount: Int?
    var engine: String?

    static func parse(_ data: Data?) -> ActiveServerMetadata {
        guard let data, let meta = try? JSONDecoder().decode(ActiveServerMetadata.self, from: data) else {
            return ActiveServerMetadata()
        }
        return meta
    }
}

/// Automatic server failover inside vpnguard-netwatch: probes the tunnel, repairs, switches to a
/// working server (another engine first) and returns to the preferred one once it answers again.
///
/// Runs only on the daemon's serial queue; every call blocks until its commands finish.
public final class NetWatchFailover {
    public private(set) var monitor: FailoverMonitor
    private let host: FailoverHost
    /// The last monitoring state written to the log, so each transition is logged exactly once.
    private var loggedState: String?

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
            publish(context)
            return monitor.policy.idleCheckInterval
        }
        logState("monitoring the tunnel")

        let probe = host.probeTunnel()
        let decision = monitor.record(probeOk: probe.ok, latencyMs: probe.latencyMs,
                                      startedAt: started, now: host.now, context: context)
        switch decision {
        case .none:
            break
        case .repairThenFailover:
            handleOutage(context)
        case .checkFailback(let preferredId):
            handleFailback(preferredId: preferredId, context: context)
        }
        publish(readContext())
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
        let candidates = FailoverMonitor.candidates(pingServers(), activeId: failedId, failedEngine: context.engine)
        var expectedActive = failedId
        for candidate in candidates.prefix(monitor.policy.maxCandidatesPerCycle) {
            guard readContext().activeServerId == expectedActive else {
                host.log("Failover: active server changed by someone else, standing down")
                monitor.abandonOutage()
                return
            }
            host.log("Failover: switching \(context.engine ?? "?") -> \(candidate.engine ?? "?") "
                     + "(\(candidate.latencyMs.map { "\($0) ms" } ?? "no RTT"))")
            if activate(candidate.id, origin: "failover"), verifyTunnel() {
                host.log("Failover: tunnel restored on the new server")
                monitor.failoverFinished(to: candidate.id, from: failedId, now: host.now)
                return
            }
            host.log("Failover: candidate did not restore the tunnel")
            expectedActive = readContext().activeServerId
        }
        host.log(candidates.isEmpty
                 ? "Failover: no reachable server; kill-switch stays armed, retrying later"
                 : "Failover: no candidate restored the tunnel; kill-switch stays armed, retrying later")
        monitor.failoverFinished(to: nil, from: failedId, now: host.now)
    }

    // MARK: - Failback

    private func handleFailback(preferredId: String, context: FailoverContext) {
        let reachable = pingServers().first(where: { $0.id == preferredId })?.reachable ?? false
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
        if activate(preferredId, origin: "failback"), verifyTunnel() {
            host.log("Failover: back on the preferred server")
            monitor.failbackFinished(success: true, from: from, to: preferredId, now: host.now)
            return
        }
        host.log("Failover: preferred server did not restore the tunnel, returning")
        if let from, readContext().activeServerId != from {
            _ = activate(from, origin: "failover")
        }
        monitor.failbackFinished(success: false, from: from, to: preferredId, now: host.now)
    }

    // MARK: - Commands

    private func activate(_ serverId: String, origin: String) -> Bool {
        guard let payload = try? JSONSerialization.data(withJSONObject: ["id": serverId, "origin": origin]) else {
            return false
        }
        return host.runCLICapturing(["server", "activate", "--stdin"], stdin: payload, timeout: 45).succeeded
    }

    private func pingServers() -> [ServerPingEntry] {
        let result = host.runCLICapturing(["server", "ping", "--json"], stdin: nil, timeout: 40)
        guard result.succeeded else { return [] }
        return (try? JSONDecoder().decode([ServerPingEntry].self, from: result.stdout)) ?? []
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
        let meta = ActiveServerMetadata.parse(host.activeServerMetadata)
        return FailoverContext(
            enabled: host.isFailoverEnabled,
            protectionWanted: host.isCLIExecutable && host.isDesiredStateOn && !host.isCaptivePauseActive,
            hasNetwork: host.hasPrimaryNetwork,
            activeServerId: meta.activeServerId,
            preferredServerId: meta.preferredServerId ?? meta.activeServerId,
            serverCount: meta.serverCount ?? 0,
            engine: meta.engine,
            isLowPowerMode: host.isLowPowerMode,
            failbackEnabled: host.isFailbackEnabled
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
