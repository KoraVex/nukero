import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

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

        if runner is BoundedProcess {
            switch findPidByExactNameNative(exactProcName) {
            case .found(let pid):
                return pid
            case .notFound:
                return nil
            case .unavailable:
                break
            }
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

    private enum NativePidLookup {
        case found(Int)
        case notFound
        case unavailable
    }

    /// Lock-free native exact process name lookup via `proc_listallpids` + `proc_name` (+ `proc_pidpath`
    /// fallback for names >= 16 bytes) to avoid spawning `pgrep -x` on every stopped daemon.
    private static func findPidByExactNameNative(_ exactProcName: String) -> NativePidLookup {
        let estimatedBytes = proc_listallpids(nil, 0)
        guard estimatedBytes > 0 else { return .unavailable }
        let capacity = Int(estimatedBytes) / MemoryLayout<pid_t>.stride + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualBytes = pids.withUnsafeMutableBufferPointer { buf -> Int32 in
            guard let base = buf.baseAddress else { return 0 }
            return proc_listallpids(base, Int32(buf.count * MemoryLayout<pid_t>.stride))
        }
        guard actualBytes > 0 else { return .unavailable }
        let count = min(pids.count, Int(actualBytes) / MemoryLayout<pid_t>.stride)

        let targetBytes = Array(exactProcName.utf8)
        let needsFullPathCheck = targetBytes.count >= 16
        var nameBuf = [CChar](repeating: 0, count: 2 * Int(MAXCOMLEN))
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)

        for i in 0..<count {
            let pid = pids[i]
            guard pid > 0 else { continue }
            let nameLen = proc_name(pid, &nameBuf, UInt32(nameBuf.count))
            if nameLen > 0 {
                let procName = String(cString: nameBuf)
                if procName == exactProcName {
                    return .found(Int(pid))
                }
                if needsFullPathCheck && exactProcName.hasPrefix(procName) {
                    let pathLen = proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count))
                    if pathLen > 0 {
                        let fullPath = String(cString: pathBuf)
                        if (fullPath as NSString).lastPathComponent == exactProcName {
                            return .found(Int(pid))
                        }
                    }
                }
            }
        }
        return .notFound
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

        if runner is BoundedProcess, let native = inspectProcessNative(pid: Int32(clamping: pidVal)) {
            info.user = native.user
            info.group = native.group
            info.isRoot = native.isRoot
            info.gid = native.gid
            return info
        }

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
        inspectProcess(serviceLabel: "com.nukero.xray", exactProcName: "nukero-xray", runner: runner)
    }

    public static func getSingboxProcessStatus(runner: CommandRunner = BoundedProcess()) -> EngineProcessSnapshot {
        inspectProcess(serviceLabel: "com.nukero.singbox", exactProcName: "nukero-singbox", runner: runner)
    }

    public static func getNetwatchProcessStatus(runner: CommandRunner = BoundedProcess()) -> NetWatchProcessSnapshot {
        let pid = getDaemonPid(serviceLabel: "com.nukero.netwatch", exactProcName: "nukero-netwatch", runner: runner)
        return NetWatchProcessSnapshot(running: pid != nil, pid: pid)
    }

    public static func getUtunStatus(runner: CommandRunner = BoundedProcess()) -> UtunStatusSnapshot {
        if runner is BoundedProcess {
            return getUtunStatusNative()
        }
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

    private static func inspectProcessNative(pid: Int32) -> (user: String?, group: String?, isRoot: Bool, gid: Int)? {
        var bsdInfo = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.stride)
        let n = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &bsdInfo, size)
        guard n == size else { return nil }
        let uid = bsdInfo.pbi_uid
        let gid = bsdInfo.pbi_gid
        let user: String?
        if let pw = getpwuid(uid), let name = pw.pointee.pw_name {
            user = String(cString: name)
        } else {
            user = String(uid)
        }
        let group: String?
        if let gr = getgrgid(gid), let name = gr.pointee.gr_name {
            group = String(cString: name)
        } else {
            group = String(gid)
        }
        return (user: user, group: group, isRoot: uid == 0, gid: Int(gid))
    }

    private static func getUtunStatusNative() -> UtunStatusSnapshot {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else {
            return UtunStatusSnapshot()
        }
        defer { freeifaddrs(ifaddr) }

        var utun99Found = false
        var utun99IP: String? = nil
        var fallbackIf: String? = nil

        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = ptr {
            let name = cur.pointee.ifa_name.map { String(cString: $0) } ?? ""
            var ipv4: String? = nil
            if let sa = cur.pointee.ifa_addr, sa.pointee.sa_family == sa_family_t(AF_INET) {
                var addrBuf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                var sin = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
                if inet_ntop(AF_INET, &sin, &addrBuf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    ipv4 = String(cString: addrBuf)
                }
            }
            if name == "utun99" {
                utun99Found = true
                if let ipv4, utun99IP == nil {
                    utun99IP = ipv4
                }
            } else if ipv4 == "172.19.0.1", fallbackIf == nil {
                fallbackIf = name
            }
            ptr = cur.pointee.ifa_next
        }

        if utun99Found {
            return UtunStatusSnapshot(active: true, interface: "utun99", ip: utun99IP)
        }
        if let fallbackIf {
            return UtunStatusSnapshot(active: true, interface: fallbackIf, ip: "172.19.0.1")
        }
        return UtunStatusSnapshot()
    }
}
