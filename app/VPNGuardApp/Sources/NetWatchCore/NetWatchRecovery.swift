import Foundation

/// What the netwatch daemon reads from and does to the system; the daemon implements it with the
/// real files and processes, tests with a recording fake.
public protocol NetWatchHost: AnyObject {
    var isCLIExecutable: Bool { get }
    /// `/var/db/vpnguard/desired_state` reads `on`.
    var isDesiredStateOn: Bool { get }
    /// `pause_token` or `pause_until` exists (an expired pause still leaves the files behind).
    var hasPauseState: Bool { get }
    /// A pause token exists or `pause_until` lies in the future.
    var isCaptivePauseActive: Bool { get }
    /// Raw contents of the 0644 active-server metadata file, if readable.
    var activeServerMetadata: Data? { get }
    func isDaemonRunning(_ label: String) -> Bool
    func kickstart(_ label: String)
    /// Runs `/usr/local/bin/vpnguard <args>` with a bounded timeout.
    func runCLI(_ args: [String], timeout: TimeInterval)
    func log(_ message: String)
}

public enum NetWatchRecovery {
    static let engineDaemons = ["xray": "com.vpnguard.xray", "awg": "com.vpnguard.awg"]

    /// Daemons to revive after wake: the active upstream engine (Xray unless the metadata says
    /// AmneziaWG) and sing-box. The inactive engine stays disabled and is never kickstarted.
    public static func managedDaemons(activeServerMetadata: Data?) -> [String] {
        var engine = "xray"
        if let data = activeServerMetadata,
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let value = object["engine"] as? String,
           engineDaemons[value] != nil {
            engine = value
        }
        return [engineDaemons[engine] ?? "com.vpnguard.xray", "com.vpnguard.singbox"]
    }

    /// Runs one fired request: wake recovery first (when the request carries a wake), then the
    /// headless sync. Returns `true` when the sync ran, so the caller starts the DNS echo cooldown.
    @discardableResult
    public static func run(_ request: NetWatchRequest, host: NetWatchHost) -> Bool {
        if request.wake {
            recoverAfterWake(host: host)
        }
        return performSyncIfEligible(reason: request.reasonText, host: host)
    }

    /// Re-arms an expired captive pause, or revives crashed daemons while protection is wanted.
    static func recoverAfterWake(host: NetWatchHost) {
        guard host.isCLIExecutable else { return }
        if host.hasPauseState {
            host.log("Wake: pause state present, running resume-if-expired")
            host.runCLI(["resume-if-expired"], timeout: 30)
            return
        }
        guard host.isDesiredStateOn else { return }
        for label in managedDaemons(activeServerMetadata: host.activeServerMetadata) where !host.isDaemonRunning(label) {
            host.log("Wake: \(label) is not running, restarting")
            host.kickstart(label)
        }
    }

    static func performSyncIfEligible(reason: String, host: NetWatchHost) -> Bool {
        guard host.isDesiredStateOn else { return false }
        guard !host.isCaptivePauseActive else {
            host.log("Skipping sync (\(reason)): Captive Portal pause is active")
            return false
        }
        guard host.isCLIExecutable else { return false }

        host.log("Running headless sync (\(reason))...")
        host.runCLI(["dns-sync"], timeout: 15)
        host.runCLI(["server", "sync-pf"], timeout: 15)
        return true
    }
}
