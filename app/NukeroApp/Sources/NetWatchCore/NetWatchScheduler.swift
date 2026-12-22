import Foundation

/// One debounced unit of work for the netwatch daemon.
public struct NetWatchRequest: Equatable {
    /// A wake happened since the last fired request: recovery must run before the sync.
    public var wake: Bool
    /// Why the request exists, newest last (for the log).
    public var reasons: [String]

    public init(wake: Bool, reasons: [String]) {
        self.wake = wake
        self.reasons = reasons
    }

    public var reasonText: String { reasons.joined(separator: "+") }
}

/// Debounce state of the netwatch daemon, as a value with no clock or queue of its own.
///
/// The daemon confines one instance to its serial sync queue. Each event method returns whether the
/// debounce timer must be (re)armed; when the timer fires the daemon calls `fire()` and runs the
/// returned request.
public struct NetWatchScheduler {
    /// Delay between the last event and the run, so a burst of network changes runs once.
    public static let debounce: TimeInterval = 2.5
    /// DNS-only changes this soon after a completed sync are our own `dns-sync` echoing back.
    public static let dnsEchoCooldown: TimeInterval = 5.0

    private static let dnsKey = "State:/Network/Global/DNS"

    private var recoveryRunning = false
    private var pending: NetWatchRequest?
    public private(set) var lastSyncCompletedAt: Date?

    public init() {}

    /// Notes a SCDynamicStore change. Returns `true` when the debounce timer must be (re)armed.
    public mutating func networkChanged(keys: [String], now: Date) -> Bool {
        let dnsOnly = !keys.isEmpty && keys.allSatisfy { $0 == Self.dnsKey }
        if dnsOnly && recoveryRunning { return false }
        if dnsOnly, let last = lastSyncCompletedAt, now.timeIntervalSince(last) < Self.dnsEchoCooldown {
            return false
        }
        enqueue(wake: false, reason: "network-change(\(keys.joined(separator: ",")))")
        return true
    }

    /// Notes a system wake. Always returns `true`: the debounce timer must be (re)armed.
    public mutating func wake() -> Bool {
        enqueue(wake: true, reason: "wake")
        return true
    }

    /// Takes the pending request when the debounce timer fires; `nil` when nothing is pending.
    public mutating func fire() -> NetWatchRequest? {
        defer { pending = nil }
        return pending
    }

    /// Keep a single merged request pending while the serial recovery worker is busy.
    public mutating func beginRecovery() -> NetWatchRequest? {
        guard !recoveryRunning, let request = fire() else { return nil }
        recoveryRunning = true
        return request
    }

    /// Returns whether another debounce must be scheduled.
    public mutating func endRecovery(syncedAt: Date?) -> Bool {
        recoveryRunning = false
        if let syncedAt { syncCompleted(at: syncedAt) }
        return pending != nil
    }

    /// Records the end of a headless sync, which starts the DNS echo cooldown.
    public mutating func syncCompleted(at date: Date) {
        lastSyncCompletedAt = date
    }

    /// Merges an event into the pending request: a later event restarts the debounce but never
    /// drops an earlier one's needs (a wake keeps its recovery when Wi-Fi rejoins right after it).
    private mutating func enqueue(wake: Bool, reason: String) {
        var request = pending ?? NetWatchRequest(wake: false, reasons: [])
        request.wake = request.wake || wake
        if !request.reasons.contains(reason) {
            request.reasons.append(reason)
        }
        pending = request
    }
}

/// Keep the fast safety check until both directory sources are live and OFF is explicit.
public enum NetWatchDesiredState {
    case on, off, unknown

    public init(raw: String?) {
        switch raw?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "on": self = .on
        case "off": self = .off
        default: self = .unknown
        }
    }

    public func pollDelay(active: TimeInterval, watching: Bool) -> TimeInterval {
        switch self {
        case .on: return active
        case .off where watching: return 600
        default: return min(15, active)
        }
    }
}

public struct DirectoryWatchRetry {
    private var delay = 1
    public init() {}

    public mutating func nextDelay() -> Int {
        defer { delay = min(15, delay * 2) }
        return delay
    }
}
