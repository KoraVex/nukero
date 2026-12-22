import CoreRuntime
import Foundation
import SystemConfiguration

/// Detection of foreign VPN tunnels, IPv6-only networks, system proxies, and DNS resolvers.
public enum NetworkConflicts {
    public static let ipv6OnlyNetworkWarning =
        "Сеть работает только по IPv6 (NAT64): Nukero туннелирует только IPv4, поэтому " +
        "интернет будет недоступен. Подключитесь к другой сети или раздайте интернет с iPhone."

    private static let tunnelIfacePrefixes = ["utun", "ppp", "ipsec", "lo"]
    private static let foreignVpnPrefixes = ["utun", "ppp", "ipsec"]
    private static let dnsNameserverRegex = try? NSRegularExpression(pattern: #"^\s*nameserver\[\d+\]\s*:\s*(\S+)"#)

    /// Reusable snapshot of `netstat -rn -f inet` and `inet6` so callers that run both
    /// `detectConflictingVPNTunnels` and `detectIPv6OnlyNetwork` avoid spawning `netstat` twice.
    public struct RoutingTableSnapshot: Sendable {
        public let inet: String?
        public let inet6: String?

        public init(inet: String?, inet6: String?) {
            self.inet = inet
            self.inet6 = inet6
        }
    }

    public static func captureRoutingTables(
        timeout: TimeInterval = 1.5,
        runner: CommandRunner = BoundedProcess()
    ) -> RoutingTableSnapshot {
        let v4: CommandOutput
        let v6: CommandOutput
        if runner is BoundedProcess {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var _v4 = CommandOutput(status: -1, stdout: "")
            var _v6 = CommandOutput(status: -1, stdout: "")
            group.enter(); queue.async { _v4 = runner.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: timeout); group.leave() }
            group.enter(); queue.async { _v6 = runner.run("/usr/sbin/netstat", ["-rn", "-f", "inet6"], timeout: timeout); group.leave() }
            group.wait()
            v4 = _v4
            v6 = _v6
        } else {
            v4 = runner.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: timeout)
            v6 = runner.run("/usr/sbin/netstat", ["-rn", "-f", "inet6"], timeout: timeout)
        }
        return RoutingTableSnapshot(
            inet: v4.succeeded ? v4.stdout : nil,
            inet6: v6.succeeded ? v6.stdout : nil
        )
    }

    public static func detectConflictingVPNTunnels(
        timeout: TimeInterval = 1.5,
        runner: CommandRunner = BoundedProcess(),
        snapshot: RoutingTableSnapshot? = nil
    ) -> [String] {
        var conflicts = Set<String>()
        let catchAllV4: Set<String> = ["default", "0.0.0.0/1", "0/1", "128.0.0.0/1", "128.0/1", "128/1"]
        let fakeipV4: Set<String> = ["198.18.0.0/15", "198.18/15", "198.18"]
        let catchAllV6: Set<String> = ["default", "::/1", "8000::/1"]

        let tables = snapshot ?? captureRoutingTables(timeout: timeout, runner: runner)
        let families: [(String, Set<String>, String?)] = [
            ("inet", catchAllV4.union(fakeipV4), tables.inet),
            ("inet6", catchAllV6, tables.inet6),
        ]

        for (family, targets, output) in families {
            guard let output else { continue }
            for line in output.components(separatedBy: .newlines) {
                let parts = line.split(whereSeparator: \.isWhitespace)
                guard parts.count >= 4 else { continue }
                let dest = String(parts[0])
                let flags = String(parts[2])
                let netif = String(parts[3])
                if dest.lowercased() == "destination" || netif.lowercased() == "netif" { continue }
                if flags.contains("I") { continue }
                if netif == "utun99" || !foreignVpnPrefixes.contains(where: { netif.hasPrefix($0) }) {
                    continue
                }
                if targets.contains(dest) || (family == "inet" && dest.hasPrefix("198.18.")) {
                    conflicts.insert(netif)
                }
            }
        }
        return conflicts.sorted()
    }

    public static func hasPhysicalDefaultRoute(_ netstatOutput: String) -> Bool {
        for line in netstatOutput.components(separatedBy: .newlines) {
            let parts = line.split(whereSeparator: \.isWhitespace)
            if parts.count >= 4 && parts[0] == "default" {
                let netif = String(parts[3])
                if !tunnelIfacePrefixes.contains(where: { netif.hasPrefix($0) }) {
                    return true
                }
            }
        }
        return false
    }

    public static func detectIPv6OnlyNetwork(
        timeout: TimeInterval = 1.5,
        runner: CommandRunner = BoundedProcess(),
        snapshot: RoutingTableSnapshot? = nil
    ) -> [String] {
        let tables = snapshot ?? captureRoutingTables(timeout: timeout, runner: runner)
        guard let v4 = tables.inet, let v6 = tables.inet6 else { return [] }
        if !hasPhysicalDefaultRoute(v4) && hasPhysicalDefaultRoute(v6) {
            return [ipv6OnlyNetworkWarning]
        }
        return []
    }

    public static func detectForeignSystemProxies(
        timeout: TimeInterval = 1.5,
        runner: CommandRunner = BoundedProcess()
    ) -> [String] {
        var kv: [String: String] = [:]
        if runner is BoundedProcess {
            guard let dict = SCDynamicStoreCopyProxies(nil) as? [String: Any] else { return [] }
            for (k, v) in dict {
                if let s = v as? String {
                    kv[k] = s
                } else if let n = v as? NSNumber {
                    kv[k] = n.stringValue
                }
            }
        } else {
            let res = runner.run("/usr/sbin/scutil", ["--proxy"], timeout: timeout)
            guard res.succeeded else { return [] }
            for line in res.stdout.components(separatedBy: .newlines) {
                if let colon = line.firstIndex(of: ":") {
                    let k = line[..<colon].trimmingCharacters(in: .whitespaces)
                    let v = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    kv[k] = v
                }
            }
        }

        var findings: [String] = []
        func checkProto(_ label: String, enKey: String, hostKey: String, portKey: String, ownPort: String) {
            if kv[enKey] == "1" {
                let h = kv[hostKey] ?? ""
                let p = kv[portKey] ?? ""
                if !((h == "127.0.0.1" || h == "localhost") && p == ownPort) {
                    findings.append("\(label) \(h):\(p)".trimmingCharacters(in: .whitespaces))
                }
            }
        }

        checkProto("HTTP", enKey: "HTTPEnable", hostKey: "HTTPProxy", portKey: "HTTPPort", ownPort: "18089")
        checkProto("HTTPS", enKey: "HTTPSEnable", hostKey: "HTTPSProxy", portKey: "HTTPSPort", ownPort: "18089")
        checkProto("SOCKS", enKey: "SOCKSEnable", hostKey: "SOCKSProxy", portKey: "SOCKSPort", ownPort: "18088")

        if kv["ProxyAutoConfigEnable"] == "1" {
            let pacURL = kv["ProxyAutoConfigURLString"] ?? ""
            if let parsed = URL(string: pacURL) {
                let pacHost = (parsed.host ?? "").lowercased()
                let pacPort = parsed.port.map(String.init) ?? ""
                if ["127.0.0.1", "localhost", "::1"].contains(pacHost) && !["18088", "18089"].contains(pacPort) {
                    findings.append("PAC \(pacURL)".trimmingCharacters(in: .whitespaces))
                }
            }
        }

        return findings
    }

    public static func detectForeignDNSResolvers(
        timeout: TimeInterval = 1.5,
        runner: CommandRunner = BoundedProcess()
    ) -> (conflicts: [String], warnings: [String]) {
        let res = runner.run("/usr/sbin/scutil", ["--dns"], timeout: timeout)
        guard res.succeeded, let regex = dnsNameserverRegex else { return ([], []) }

        var conflicts = Set<String>()
        var warnings = Set<String>()
        for line in res.stdout.components(separatedBy: .newlines) {
            let ns = line as NSString
            guard let match = regex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)),
                  match.numberOfRanges >= 2 else {
                continue
            }
            let ip = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespaces)
            if ip.hasPrefix("198.18.") {
                conflicts.insert(ip)
            } else if ip == "127.0.0.1" || ip == "::1" {
                warnings.insert(ip)
            }
        }
        return (conflicts.sorted(), warnings.sorted())
    }
}
