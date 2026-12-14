import CoreRuntime
import Foundation
import VPNGuardSchema

/// Upstream proxy engine registry (Xray or AmneziaWG behind `127.0.0.1:18088/18089`).
/// Matches `src/vpnguard_core/upstream_engine.py` 1:1.
public enum UpstreamEngineRegistry {
    public struct EngineSpec: Equatable, Sendable {
        public let kind: UpstreamEngineKind
        public let label: String
        public let title: String
        public let plistPath: String
        public let binaryPath: String
        public let processName: String
        public let configPath: String
        public let logPath: String
    }

    public static let awgProtocols: Set<String> = [
        ServerProfile.amneziaWGProtocol,
        ServerProfile.wireGuardProtocol
    ]

    public static func spec(for engine: UpstreamEngineKind, paths: VPNGuardPaths = .system) -> EngineSpec {
        switch engine {
        case .xray:
            return EngineSpec(
                kind: .xray,
                label: "com.vpnguard.xray",
                title: "Xray",
                plistPath: "/Library/LaunchDaemons/com.vpnguard.xray.plist",
                binaryPath: paths.xrayBin,
                processName: "vpnguard-xray",
                configPath: paths.xrayConfPath,
                logPath: paths.logXrayPath
            )
        case .amneziaWG:
            return EngineSpec(
                kind: .amneziaWG,
                label: "com.vpnguard.awg",
                title: "AmneziaWG",
                plistPath: "/Library/LaunchDaemons/com.vpnguard.awg.plist",
                binaryPath: paths.awgBin,
                processName: "vpnguard-awg",
                configPath: paths.awgConfPath,
                logPath: paths.logAwgPath
            )
        }
    }

    public static func engineForProtocol(_ proto: String?) -> UpstreamEngineKind {
        guard let proto else { return .xray }
        return awgProtocols.contains(proto.lowercased()) ? .amneziaWG : .xray
    }

    public static func engineForServer(_ server: JSONValue?) -> UpstreamEngineKind {
        guard let obj = server?.objectValue else { return .xray }
        return engineForProtocol(obj["protocol"]?.stringValue)
    }

    public static func engineService(_ engine: UpstreamEngineKind, paths: VPNGuardPaths = .system) -> String {
        "system/\(spec(for: engine, paths: paths).label)"
    }

    public static func otherEngines(than engine: UpstreamEngineKind) -> [UpstreamEngineKind] {
        UpstreamEngineKind.allCases.filter { $0 != engine }
    }

    public static func activeEngine(
        paths: VPNGuardPaths = .system,
        serversPath: String? = nil,
        metaPath: String? = nil
    ) -> UpstreamEngineKind {
        if let fromStore = activeEngineFromStore(path: serversPath ?? paths.serversFilePath) {
            return fromStore
        }
        if let fromMeta = activeEngineFromMeta(path: metaPath ?? paths.activeServerMetaPath) {
            return fromMeta
        }
        return .xray
    }

    private static func activeEngineFromStore(path: String) -> UpstreamEngineKind? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? JSONValue.parse(data: data),
              let activeId = root["activeId"]?.stringValue,
              let servers = root["servers"]?.arrayValue else {
            return nil
        }
        for srv in servers {
            if srv["id"]?.stringValue == activeId {
                return engineForServer(srv)
            }
        }
        return nil
    }

    private static func activeEngineFromMeta(path: String) -> UpstreamEngineKind? {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let root = try? JSONValue.parse(data: data),
              let raw = root["engine"]?.stringValue else {
            return nil
        }
        return UpstreamEngineKind(rawValue: raw)
    }

    public static func getEngineProcessStatus(
        _ engine: UpstreamEngineKind,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> EngineProcessSnapshot {
        let s = spec(for: engine, paths: paths)
        return DaemonStatusReader.inspectProcess(
            serviceLabel: s.label,
            exactProcName: s.processName,
            engine: engine.rawValue,
            runner: runner
        )
    }

    public static func readAwgStatus(paths: VPNGuardPaths = .system, statusPath: String? = nil) -> [String: JSONValue]? {
        let target = statusPath ?? paths.awgStatusPath
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: target)),
              let parsed = try? JSONValue.parse(data: data),
              let obj = parsed.objectValue else {
            return nil
        }
        return obj
    }

    public static func awgHandshakeAgeSec(status: [String: JSONValue]?, now: TimeInterval = Date().timeIntervalSince1970) -> Int? {
        guard let status else { return nil }
        let last: Int64
        if let i = status["lastHandshakeUnix"]?.int64Value {
            last = i
        } else if let d = status["lastHandshakeUnix"]?.doubleValue {
            last = Int64(d)
        } else {
            return nil
        }
        guard last > 0 else { return nil }
        return max(0, Int(now - TimeInterval(last)))
    }

    public static func awgStatusBelongsTo(status: [String: JSONValue]?, pid: Int?) -> Bool {
        guard let status, let pid else { return false }
        guard let statusPid = status["pid"]?.intValue else { return false }
        return statusPid == pid
    }

    public static func upstreamStatus(
        engine: UpstreamEngineKind? = nil,
        proc: EngineProcessSnapshot? = nil,
        paths: VPNGuardPaths = .system,
        now: TimeInterval = Date().timeIntervalSince1970,
        runner: CommandRunner = BoundedProcess()
    ) -> UpstreamEngineStatus {
        let eng = engine ?? activeEngine(paths: paths)
        let p = proc ?? getEngineProcessStatus(eng, paths: paths, runner: runner)
        var handshakeAge: Int?
        if eng == .amneziaWG && p.running {
            let status = readAwgStatus(paths: paths)
            if awgStatusBelongsTo(status: status, pid: p.pid) && (status?["up"]?.boolValue == true) {
                handshakeAge = awgHandshakeAgeSec(status: status, now: now)
            }
        }
        return UpstreamEngineStatus(
            engine: eng.rawValue,
            running: p.running,
            pid: p.pid,
            user: p.user,
            gid: p.group,
            lastHandshakeAgeSec: handshakeAge
        )
    }

    public static func startEngine(
        _ engine: UpstreamEngineKind,
        timeout: TimeInterval = 15,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> (ok: Bool, error: String) {
        for other in otherEngines(than: engine) {
            stopEngine(other, disable: true, paths: paths, runner: runner)
        }
        let s = spec(for: engine, paths: paths)
        LogRotation.rotateDaemonLogIfNeeded(path: s.logPath, ownerUser: "_vpnguard_proxy", groupName: "vpnguard-proxy")
        let svc = engineService(engine, paths: paths)
        Launchctl.setServiceEnabled(svc, enabled: true, runner: runner)
        return Launchctl.startOrRestart(service: svc, plistPath: s.plistPath, timeout: timeout, runner: runner)
    }

    public static func stopEngine(
        _ engine: UpstreamEngineKind,
        disable: Bool = true,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) {
        let svc = engineService(engine, paths: paths)
        if disable {
            Launchctl.setServiceEnabled(svc, enabled: false, runner: runner)
        }
        Launchctl.bootout(service: svc, timeout: 15, runner: runner)
    }

    public static func killEngineProcesses(paths: VPNGuardPaths = .system, runner: CommandRunner = BoundedProcess()) {
        for eng in UpstreamEngineKind.allCases {
            let s = spec(for: eng, paths: paths)
            _ = runner.run("/usr/bin/pkill", ["-9", "-x", s.processName], timeout: 5)
        }
    }

    public static func engineBinaryAvailable(_ engine: UpstreamEngineKind, paths: VPNGuardPaths = .system) -> Bool {
        FileManager.default.fileExists(atPath: spec(for: engine, paths: paths).binaryPath)
    }
}
