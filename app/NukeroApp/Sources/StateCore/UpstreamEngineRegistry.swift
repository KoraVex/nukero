import CoreRuntime
import Foundation
import NukeroSchema

/// Upstream proxy engine registry (Xray or AmneziaWG behind `127.0.0.1:18088/18089`).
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

    public static func spec(for engine: UpstreamEngineKind, paths: NukeroPaths = .system) -> EngineSpec {
        switch engine {
        case .xray:
            return EngineSpec(
                kind: .xray,
                label: "com.nukero.xray",
                title: "Xray",
                plistPath: "/Library/LaunchDaemons/com.nukero.xray.plist",
                binaryPath: paths.xrayBin,
                processName: "nukero-xray",
                configPath: paths.xrayConfPath,
                logPath: paths.logXrayPath
            )
        case .amneziaWG:
            return EngineSpec(
                kind: .amneziaWG,
                label: "com.nukero.awg",
                title: "AmneziaWG",
                plistPath: "/Library/LaunchDaemons/com.nukero.awg.plist",
                binaryPath: paths.awgBin,
                processName: "nukero-awg",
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

    public static func engineService(_ engine: UpstreamEngineKind, paths: NukeroPaths = .system) -> String {
        "system/\(spec(for: engine, paths: paths).label)"
    }

    public static func otherEngines(than engine: UpstreamEngineKind) -> [UpstreamEngineKind] {
        UpstreamEngineKind.allCases.filter { $0 != engine }
    }

    public static func activeEngine(
        paths: NukeroPaths = .system,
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
        paths: NukeroPaths = .system,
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

    public static func readAwgStatus(paths: NukeroPaths = .system, statusPath: String? = nil) -> [String: JSONValue]? {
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
        paths: NukeroPaths = .system,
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
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> (ok: Bool, error: String) {
        // A KeepAlive job may have no PID while launchd schedules its restart.
        // Always complete disable + bootout before enabling another GID 889 job.
        for other in otherEngines(than: engine) {
            let stopped = stopEngine(other, paths: paths, runner: runner)
            guard stopped.ok else { return stopped }
        }
        let spec = spec(for: engine, paths: paths)
        LogRotation.rotateDaemonLogIfNeeded(path: spec.logPath, ownerUser: "_nukero_proxy", groupName: "nukero-proxy")
        let svc = engineService(engine, paths: paths)
        guard runner.run(Launchctl.binary, ["enable", svc], timeout: 10).succeeded else {
            return (false, "launchctl enable failed for \(svc)")
        }
        return Launchctl.startOrRestart(service: svc, plistPath: spec.plistPath, timeout: timeout, runner: runner)
    }

    @discardableResult
    public static func stopEngine(
        _ engine: UpstreamEngineKind,
        disable: Bool = true,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> (ok: Bool, error: String) {
        let svc = engineService(engine, paths: paths)
        if disable && !runner.run(Launchctl.binary, ["disable", svc], timeout: 10).succeeded {
            return (false, "launchctl disable failed for \(svc)")
        }
        let result = runner.run(Launchctl.binary, ["bootout", svc], timeout: 15)
        if result.succeeded { return (true, "") }
        if !result.timedOut {
            // bootout also fails when the job has already been removed.
            let probe = runner.run(Launchctl.binary, ["print", svc], timeout: 5)
            if !probe.timedOut && probe.status == 113 { return (true, "") }
        }
        return (false, "Could not confirm launchctl bootout for \(svc)")
    }

    public static func killEngineProcesses(paths: NukeroPaths = .system, runner: CommandRunner = BoundedProcess()) {
        for eng in UpstreamEngineKind.allCases {
            let s = spec(for: eng, paths: paths)
            _ = runner.run("/usr/bin/pkill", ["-9", "-x", s.processName], timeout: 5)
        }
    }

    public static func engineBinaryAvailable(_ engine: UpstreamEngineKind, paths: NukeroPaths = .system) -> Bool {
        FileManager.default.fileExists(atPath: spec(for: engine, paths: paths).binaryPath)
    }
}
