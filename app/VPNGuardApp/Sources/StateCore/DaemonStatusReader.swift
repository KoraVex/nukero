import CoreRuntime
import Foundation
import VPNGuardSchema

public struct EngineProcessSnapshot: Equatable, Codable, Sendable {
    public var engine: String?
    public var running: Bool
    @ExplicitNull public var pid: Int?
    @ExplicitNull public var user: String?
    @ExplicitNull public var group: String?
    public var isRoot: Bool
    @ExplicitNull public var gid: Int?

    public init(
        engine: String? = nil,
        running: Bool = false,
        pid: Int? = nil,
        user: String? = nil,
        group: String? = nil,
        isRoot: Bool = false,
        gid: Int? = nil
    ) {
        self.engine = engine
        self.running = running
        self._pid = ExplicitNull(wrappedValue: pid)
        self._user = ExplicitNull(wrappedValue: user)
        self._group = ExplicitNull(wrappedValue: group)
        self.isRoot = isRoot
        self._gid = ExplicitNull(wrappedValue: gid)
    }

    enum CodingKeys: String, CodingKey {
        case engine
        case running
        case pid
        case user
        case group
        case isRoot = "is_root"
        case gid
    }
}

public struct NetWatchProcessSnapshot: Equatable, Codable, Sendable {
    public var running: Bool
    @ExplicitNull public var pid: Int?

    public init(running: Bool = false, pid: Int? = nil) {
        self.running = running
        self._pid = ExplicitNull(wrappedValue: pid)
    }
}

public struct UtunStatusSnapshot: Equatable, Codable, Sendable {
    public var active: Bool
    @ExplicitNull public var interface: String?
    @ExplicitNull public var ip: String?

    public init(active: Bool = false, interface: String? = nil, ip: String? = nil) {
        self.active = active
        self._interface = ExplicitNull(wrappedValue: interface)
        self._ip = ExplicitNull(wrappedValue: ip)
    }
}

/// Inspects Xray, sing-box, netwatch LaunchDaemons and the `utun99` TUN interface.
/// Matches `src/vpnguard_core/daemon_status.py` 1:1.
public enum DaemonStatusReader {
    private static let pidRegex = try? NSRegularExpression(pattern: #"^\s*pid\s*=\s*(\d+)"#, options: [.anchorsMatchLines])

    public static func getDaemonPid(
        serviceLabel: String,
        exactProcName: String,
        runner: CommandRunner = BoundedProcess()
    ) -> Int? {
        let resLc = runner.run("/bin/launchctl", ["print", "system/\(serviceLabel)"], timeout: 3.0)
        if resLc.succeeded && resLc.stdout.contains("state = running"),
           let pidRegex,
           let match = pidRegex.firstMatch(in: resLc.stdout, range: NSRange(location: 0, length: (resLc.stdout as NSString).length)),
           match.numberOfRanges >= 2,
           let range = Range(match.range(at: 1), in: resLc.stdout),
           let pidVal = Int(resLc.stdout[range]),
           pidVal > 0 {
            return pidVal
        }

        let resPgrep = runner.run("/usr/bin/pgrep", ["-x", exactProcName], timeout: 3.0)
        if resPgrep.succeeded {
            if let first = resPgrep.stdout.split(whereSeparator: \.isWhitespace).first,
               let pidVal = Int(first),
               pidVal > 0 {
                return pidVal
            }
        }
        return nil
    }

    public static func inspectProcess(
        serviceLabel: String,
        exactProcName: String,
        engine: String? = nil,
        runner: CommandRunner = BoundedProcess()
    ) -> EngineProcessSnapshot {
        var info = EngineProcessSnapshot(engine: engine)
        guard let pidVal = getDaemonPid(serviceLabel: serviceLabel, exactProcName: exactProcName, runner: runner) else {
            return info
        }
        info.pid = pidVal
        info.running = true

        let resPs = runner.run("/bin/ps", ["-o", "user,group,uid,gid", "-p", String(pidVal)], timeout: 3.0)
        if resPs.succeeded {
            let lines = resPs.stdout
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if lines.count > 1 {
                let parts = lines[1].split(whereSeparator: \.isWhitespace)
                if parts.count >= 4 {
                    info.user = String(parts[0])
                    info.group = String(parts[1])
                    if let uid = Int(parts[2]) {
                        info.isRoot = (uid == 0)
                    }
                    if let gid = Int(parts[3]) {
                        info.gid = gid
                    }
                }
            }
        }
        return info
    }

    public static func getXrayProcessStatus(runner: CommandRunner = BoundedProcess()) -> EngineProcessSnapshot {
        inspectProcess(serviceLabel: "com.vpnguard.xray", exactProcName: "vpnguard-xray", runner: runner)
    }

    public static func getSingboxProcessStatus(runner: CommandRunner = BoundedProcess()) -> EngineProcessSnapshot {
        inspectProcess(serviceLabel: "com.vpnguard.singbox", exactProcName: "vpnguard-singbox", runner: runner)
    }

    public static func getNetwatchProcessStatus(runner: CommandRunner = BoundedProcess()) -> NetWatchProcessSnapshot {
        let pid = getDaemonPid(serviceLabel: "com.vpnguard.netwatch", exactProcName: "vpnguard-netwatch", runner: runner)
        return NetWatchProcessSnapshot(running: pid != nil, pid: pid)
    }

    public static func getUtunStatus(runner: CommandRunner = BoundedProcess()) -> UtunStatusSnapshot {
        let res = runner.run("/sbin/ifconfig", ["utun99"], timeout: 3.0)
        if res.succeeded {
            var ip: String?
            for line in res.stdout.components(separatedBy: .newlines) {
                if line.contains("inet ") {
                    let parts = line.trimmingCharacters(in: .whitespaces).split(whereSeparator: \.isWhitespace)
                    if let idx = parts.firstIndex(of: "inet"), idx + 1 < parts.count {
                        ip = String(parts[idx + 1])
                        break
                    }
                }
            }
            return UtunStatusSnapshot(active: true, interface: "utun99", ip: ip)
        }

        let resAll = runner.run("/sbin/ifconfig", [], timeout: 3.0)
        if resAll.succeeded {
            var curIf: String?
            for line in resAll.stdout.components(separatedBy: .newlines) {
                if let first = line.first, first != "\t", first != " " {
                    curIf = line.split(separator: ":", maxSplits: 1).first.map(String.init)
                } else if line.contains("inet 172.19.0.1") {
                    return UtunStatusSnapshot(active: true, interface: curIf, ip: "172.19.0.1")
                }
            }
        }
        return UtunStatusSnapshot()
    }
}
