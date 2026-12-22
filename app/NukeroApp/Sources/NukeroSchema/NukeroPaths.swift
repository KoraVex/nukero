import Foundation

/// Single source of truth for the CLI/backend version string; kept in sync with root `VERSION`
/// and verified by `ContractTests`.
public enum NukeroVersion {
    public static let current = "1.7.0"
}

/// Shared numeric and protocol constants.
public enum NukeroConstants {
    public static let lanAllowMaxHosts = 32
    public static let managedDNSServer = "1.1.1.1"
    public static let maxStdinBytes = 1024 * 1024
    public static let logRotateMaxBytes: UInt64 = 8 * 1024 * 1024
    public static let logMaxMode: mode_t = 0o640
    public static let awgHandshakeFreshSec = 180
    public static let xhttpXmuxMinConnections = 6
    public static let socksPort = 18088
    public static let httpProxyPort = 18089
    public static let clashApiPort = 9090
    public static let loopbackHost = "127.0.0.1"
}

/// Injected filesystem layout for all Nukero backend modules.
///
/// Production binaries always use `.system`; tests and golden harnesses inject `.under(root:)`
/// without any environment-variable path overrides in privileged binaries.
public struct NukeroPaths: Equatable, Sendable {
    public let runDir: String
    public let stateLockPath: String
    public let pauseUntilFile: String
    public let pauseTokenFile: String
    public let pauseWatcherPidFile: String

    public let etcDir: String
    public let rulesetsDir: String
    public let rulesFilePath: String
    public let singboxConfPath: String
    public let xrayConfPath: String
    public let awgConfPath: String
    public let serversFilePath: String
    public let activeServerMetaPath: String
    public let dnsBackupPath: String
    public let apiSecretPath: String
    public let pfEgressFile: String
    public let lanAllowJsonPath: String
    public let lanAllowTxtPath: String

    public let dbDir: String
    public let desiredStatePath: String
    public let failoverSettingsPath: String
    public let deviceIdPath: String
    public let failoverStatePath: String
    public let needsReconnectPath: String
    public let referenceIPPath: String
    public let awgStatusDir: String
    public let awgStatusPath: String

    public let pfConfPath: String
    public let pfAnchorFile: String

    public let logSingboxPath: String
    public let logXrayPath: String
    public let logAwgPath: String
    public let logPfPath: String
    public let logNetwatchPath: String
    public let logCliPath: String

    public let execHelperPath: String
    public let netwatchBin: String
    public let singboxBin: String
    public let xrayBin: String
    public let awgBin: String
    public let cliBin: String
    public let gid890ExecBin: String
    public let probeBin: String
    public let pfBootScriptPath: String

    public init(
        runDir: String = "/var/run/nukero",
        etcDir: String = "/usr/local/etc/nukero",
        dbDir: String = "/var/db/nukero",
        logDir: String = "/var/log",
        pfConfPath: String = "/etc/pf.conf",
        pfAnchorFile: String = "/etc/pf.anchors/nukero",
        execHelperPath: String = "/usr/local/bin/nukero-exec",
        cliBin: String = "/usr/local/bin/nukero",
        libexecDir: String = "/usr/local/libexec",
        rulesetsDir: String = "/usr/local/share/nukero/rulesets"
    ) {
        self.runDir = runDir
        self.stateLockPath = (runDir as NSString).appendingPathComponent("state.lock")
        self.pauseUntilFile = (runDir as NSString).appendingPathComponent("pause_until")
        self.pauseTokenFile = (runDir as NSString).appendingPathComponent("pause_token")
        self.pauseWatcherPidFile = (runDir as NSString).appendingPathComponent("pause_watcher.pid")
        self.failoverStatePath = (runDir as NSString).appendingPathComponent("failover_state.json")
        self.needsReconnectPath = (runDir as NSString).appendingPathComponent("needs_reconnect")
        self.referenceIPPath = (runDir as NSString).appendingPathComponent("reference_ip.json")

        self.etcDir = etcDir
        self.rulesetsDir = rulesetsDir
        self.rulesFilePath = (etcDir as NSString).appendingPathComponent("rules.json")
        self.singboxConfPath = (etcDir as NSString).appendingPathComponent("sing-box.json")
        self.xrayConfPath = (etcDir as NSString).appendingPathComponent("xray.json")
        self.awgConfPath = (etcDir as NSString).appendingPathComponent("awg.json")
        self.serversFilePath = (etcDir as NSString).appendingPathComponent("servers.json")
        self.activeServerMetaPath = (etcDir as NSString).appendingPathComponent("active_server.json")
        self.dnsBackupPath = (etcDir as NSString).appendingPathComponent("dns_backup.json")
        self.apiSecretPath = (etcDir as NSString).appendingPathComponent("api_secret")
        self.pfEgressFile = (etcDir as NSString).appendingPathComponent("pf.egress.conf")
        self.lanAllowJsonPath = (etcDir as NSString).appendingPathComponent("lan_allow.json")
        self.lanAllowTxtPath = (etcDir as NSString).appendingPathComponent("gid888_lan_allow.txt")

        self.dbDir = dbDir
        self.desiredStatePath = (dbDir as NSString).appendingPathComponent("desired_state")
        self.failoverSettingsPath = (dbDir as NSString).appendingPathComponent("failover.json")
        self.deviceIdPath = (dbDir as NSString).appendingPathComponent("device_id")
        self.awgStatusDir = (dbDir as NSString).appendingPathComponent("awg")
        self.awgStatusPath = (self.awgStatusDir as NSString).appendingPathComponent("status.json")

        self.pfConfPath = pfConfPath
        self.pfAnchorFile = pfAnchorFile

        self.logSingboxPath = (logDir as NSString).appendingPathComponent("nukero-singbox.log")
        self.logXrayPath = (logDir as NSString).appendingPathComponent("nukero-xray.log")
        self.logAwgPath = (logDir as NSString).appendingPathComponent("nukero-awg.log")
        self.logPfPath = (logDir as NSString).appendingPathComponent("nukero.log")
        self.logNetwatchPath = (logDir as NSString).appendingPathComponent("nukero-netwatch.log")
        self.logCliPath = (logDir as NSString).appendingPathComponent("nukero-cli.log")

        self.execHelperPath = execHelperPath
        self.netwatchBin = (libexecDir as NSString).appendingPathComponent("nukero-netwatch")
        self.singboxBin = (libexecDir as NSString).appendingPathComponent("nukero-singbox")
        self.xrayBin = (libexecDir as NSString).appendingPathComponent("nukero-xray")
        self.awgBin = (libexecDir as NSString).appendingPathComponent("nukero-awg")
        self.cliBin = cliBin
        self.gid890ExecBin = (libexecDir as NSString).appendingPathComponent("nukero-gid890-exec")
        self.probeBin = (libexecDir as NSString).appendingPathComponent("nukero-probe")
        self.pfBootScriptPath = (libexecDir as NSString).appendingPathComponent("nukero-pf-boot.sh")
    }

    /// Standard macOS production paths.
    public static let system = NukeroPaths()

    /// Sandboxed directory layout rooted at `root` for unit tests and golden parity harnesses.
    public static func under(root: String) -> NukeroPaths {
        let base = root as NSString
        return NukeroPaths(
            runDir: base.appendingPathComponent("var/run/nukero"),
            etcDir: base.appendingPathComponent("usr/local/etc/nukero"),
            dbDir: base.appendingPathComponent("var/db/nukero"),
            logDir: base.appendingPathComponent("var/log"),
            pfConfPath: base.appendingPathComponent("etc/pf.conf"),
            pfAnchorFile: base.appendingPathComponent("etc/pf.anchors/nukero"),
            execHelperPath: base.appendingPathComponent("usr/local/bin/nukero-exec"),
            cliBin: base.appendingPathComponent("usr/local/bin/nukero"),
            libexecDir: base.appendingPathComponent("usr/local/libexec"),
            rulesetsDir: base.appendingPathComponent("usr/local/share/nukero/rulesets")
        )
    }
}
