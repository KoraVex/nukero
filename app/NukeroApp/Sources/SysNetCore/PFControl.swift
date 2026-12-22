import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Parsed status of macOS Packet Filter (`pfctl`) and the `nukero` / `nukero/egress` anchors.
public struct PFStatus: Equatable, Codable, Sendable {
    public var readable = false
    public var enabled: Bool
    public var mainAnchorLinked: Bool
    public var anchorLoaded: Bool
    public var rulesCount: Int
    public var rules: [String]
    public var egressRules: [String]
    public var blockedPackets: Int
    public var hasGroup888: Bool
    public var hasGroup889: Bool
    public var hasGroup890: Bool
    public var hasGlobalKillswitch: Bool
    public var exitTableIps: [String]

    public init(
        enabled: Bool = false,
        mainAnchorLinked: Bool = false,
        anchorLoaded: Bool = false,
        rulesCount: Int = 0,
        rules: [String] = [],
        egressRules: [String] = [],
        blockedPackets: Int = 0,
        hasGroup888: Bool = false,
        hasGroup889: Bool = false,
        hasGroup890: Bool = false,
        hasGlobalKillswitch: Bool = false,
        exitTableIps: [String] = []
    ) {
        self.enabled = enabled
        self.mainAnchorLinked = mainAnchorLinked
        self.anchorLoaded = anchorLoaded
        self.rulesCount = rulesCount
        self.rules = rules
        self.egressRules = egressRules
        self.blockedPackets = blockedPackets
        self.hasGroup888 = hasGroup888
        self.hasGroup889 = hasGroup889
        self.hasGroup890 = hasGroup890
        self.hasGlobalKillswitch = hasGlobalKillswitch
        self.exitTableIps = exitTableIps
    }

    enum CodingKeys: String, CodingKey {
        case enabled
        case mainAnchorLinked = "main_anchor_linked"
        case anchorLoaded = "anchor_loaded"
        case rulesCount = "rules_count"
        case rules
        case egressRules = "egress_rules"
        case blockedPackets = "blocked_packets"
        case hasGroup888 = "has_group_888"
        case hasGroup889 = "has_group_889"
        case hasGroup890 = "has_group_890"
        case hasGlobalKillswitch = "has_global_killswitch"
        case exitTableIps = "exit_table_ips"
    }
}

/// PF inspection, blocked-packet parsing, stale state flushing, and `<gid888_lan_allow>` table management.
public enum PFControl {
    public static let pfctl = "/sbin/pfctl"
    public static let ifconfig = "/sbin/ifconfig"
    public static let lanAllowTable = "gid888_lan_allow"

    private static let packetsRegex = try? NSRegularExpression(pattern: #"Packets:\s*(\d+)"#)
    private static let ipv4Regex = try? NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)

    /// Extract total packets blocked by kill-switch rules from `pfctl -s rules -v` output.
    public static func parseBlockedPackets(_ lines: [String]) -> Int {
        var totalBlocked = 0
        var isBlockRule = false
        for rawLine in lines {
            let s = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if s.hasPrefix("block ") {
                isBlockRule = true
            } else if isBlockRule && s.contains("[ Evaluations:") && s.contains("Packets:") {
                if let packetsRegex,
                   let match = packetsRegex.firstMatch(in: s, range: NSRange(location: 0, length: (s as NSString).length)),
                   match.numberOfRanges >= 2,
                   let r = Range(match.range(at: 1), in: s),
                   let count = Int(s[r]) {
                    let (sum, overflow) = totalBlocked.addingReportingOverflow(count)
                    totalBlocked = overflow ? Int.max : sum
                }
                isBlockRule = false
            } else if !s.hasPrefix("[") {
                isBlockRule = false
            }
        }
        return totalBlocked
    }

    /// Lightweight check for whether the `nukero` PF anchor currently has any rules loaded (1 `pfctl` call).
    public static func isAnchorLoaded(runner: CommandRunner = BoundedProcess()) -> Bool {
        anchorPresence(runner: runner) == true
    }

    /// nil means that PF could not be inspected. Never report a verified shutdown in that case.
    public static func anchorPresence(runner: CommandRunner = BoundedProcess()) -> Bool? {
        let res = runner.runPrivileged(pfctl, ["-a", "nukero", "-s", "rules"], timeout: 5.0)
        guard res.succeeded else { return nil }
        return res.stdout.components(separatedBy: .newlines).contains {
            let trimmed = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !trimmed.isEmpty && !trimmed.hasPrefix("[")
        }
    }

    public static func getStatus(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> PFStatus {
        var status = PFStatus()

        let resInfo: CommandOutput
        let resSr: CommandOutput
        let resRules: CommandOutput
        let resEgress: CommandOutput

        if runner.allowsConcurrentCommands {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var _info = CommandOutput(status: -1, stdout: "")
            var _sr = CommandOutput(status: -1, stdout: "")
            var _rules = CommandOutput(status: -1, stdout: "")
            var _egress = CommandOutput(status: -1, stdout: "")
            group.enter(); queue.async { _info = runner.runPrivileged(pfctl, ["-s", "info"], timeout: 5.0); group.leave() }
            group.enter(); queue.async { _sr = runner.runPrivileged(pfctl, ["-sr"], timeout: 5.0); group.leave() }
            group.enter(); queue.async { _rules = runner.runPrivileged(pfctl, ["-a", "nukero", "-s", "rules", "-v"], timeout: 5.0); group.leave() }
            group.enter(); queue.async { _egress = runner.runPrivileged(pfctl, ["-a", "nukero/egress", "-s", "rules"], timeout: 5.0); group.leave() }
            group.wait()
            resInfo = _info
            resSr = _sr
            resRules = _rules
            resEgress = _egress
        } else {
            resInfo = runner.runPrivileged(pfctl, ["-s", "info"], timeout: 5.0)
            resSr = runner.runPrivileged(pfctl, ["-sr"], timeout: 5.0)
            resRules = runner.runPrivileged(pfctl, ["-a", "nukero", "-s", "rules", "-v"], timeout: 5.0)
            resEgress = runner.runPrivileged(pfctl, ["-a", "nukero/egress", "-s", "rules"], timeout: 5.0)
        }

        if resInfo.succeeded && resInfo.stdout.contains("Status: Enabled") {
            status.enabled = true
        }

        status.mainAnchorLinked = resSr.succeeded && resSr.stdout.components(separatedBy: .newlines).contains {
            let rule = $0.trimmingCharacters(in: .whitespaces)
            return rule == "anchor \"nukero\"" || rule.hasPrefix("anchor \"nukero\" ")
        }

        status.readable = resInfo.succeeded && resSr.succeeded && resRules.succeeded
            && (status.enabled || resInfo.stdout.contains("Status: Disabled"))
        if resRules.succeeded {
            let rawLines = resRules.stdout.components(separatedBy: .newlines)
            status.blockedPackets = parseBlockedPackets(rawLines)
            let lines = rawLines
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty && !$0.hasPrefix("[") }
            status.rules = lines
            status.rulesCount = lines.count
            status.anchorLoaded = !lines.isEmpty
            status.hasGroup888 = lines.contains { $0.contains("888") }
            status.hasGroup890 = lines.contains { $0.contains("890") }
            status.hasGlobalKillswitch = lines.contains { $0 == "block return out quick all" }
        }

        let egressTrimmed = resEgress.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if resEgress.succeeded && !egressTrimmed.isEmpty {
            let egLines = egressTrimmed
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            status.egressRules = egLines
            status.rulesCount += egLines.count
            status.hasGroup889 = egLines.contains { $0.contains("889") && $0.contains("pass out quick") }
            var foundIps: [String] = []
            if let ipv4Regex {
                for line in egLines {
                    let ns = line as NSString
                    for match in ipv4Regex.matches(in: line, range: NSRange(location: 0, length: ns.length)) {
                        let ip = ns.substring(with: match.range)
                        if !foundIps.contains(ip) {
                            foundIps.append(ip)
                        }
                    }
                }
            }
            status.exitTableIps = foundIps
        } else {
            status.hasGroup889 = status.rules.contains { $0.contains("889") && $0.contains("pass out quick") }
        }

        return status
    }

    public static func getBlockedPackets(runner: CommandRunner = BoundedProcess()) -> Int {
        let res = runner.runPrivileged(pfctl, ["-a", "nukero", "-s", "rules", "-v"], timeout: 5.0)
        guard res.succeeded else { return 0 }
        return parseBlockedPackets(res.stdout.components(separatedBy: .newlines))
    }

    /// Reads, without changing anything, whether the kill-switch is in force in the kernel right now.
    /// Unlike `getStatus`, a missing `anchor "nukero"` line in `/etc/pf.conf` does not count: only the
    /// loaded main ruleset decides whether the anchor is evaluated.
    public static func killSwitchHealth(runner: CommandRunner = BoundedProcess()) -> KillSwitchHealth {
        let info: CommandOutput
        let main: CommandOutput
        let anchor: CommandOutput
        if runner.allowsConcurrentCommands {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .utility)
            var _info = CommandOutput(status: -1, stdout: "")
            var _main = CommandOutput(status: -1, stdout: "")
            var _anchor = CommandOutput(status: -1, stdout: "")
            group.enter(); queue.async { _info = runner.runPrivileged(pfctl, ["-s", "info"], timeout: 5.0); group.leave() }
            group.enter(); queue.async { _main = runner.runPrivileged(pfctl, ["-sr"], timeout: 5.0); group.leave() }
            group.enter(); queue.async { _anchor = runner.runPrivileged(pfctl, ["-a", "nukero", "-s", "rules"], timeout: 5.0); group.leave() }
            group.wait()
            info = _info
            main = _main
            anchor = _anchor
        } else {
            info = runner.runPrivileged(pfctl, ["-s", "info"], timeout: 5.0)
            main = runner.runPrivileged(pfctl, ["-sr"], timeout: 5.0)
            anchor = runner.runPrivileged(pfctl, ["-a", "nukero", "-s", "rules"], timeout: 5.0)
        }
        guard info.succeeded, main.succeeded, anchor.succeeded else {
            let failed = [("pfctl -s info", info), ("pfctl -sr", main), ("pfctl -a nukero -s rules", anchor)]
                .filter { !$0.1.succeeded }
                .map { $0.1.timedOut ? "\($0.0) timed out" : "\($0.0) exit \($0.1.status)" }
            return .unknown(failed.joined(separator: ", "))
        }
        return parseKillSwitchHealth(info: info.stdout, mainRules: main.stdout, anchorRules: anchor.stdout)
    }

    /// Pure part of `killSwitchHealth`: PF enabled, the main ruleset (`pfctl -sr`) jumps into `anchor "nukero"`, and that
    /// anchor ends with the global `block return out quick all`.
    public static func parseKillSwitchHealth(info: String, mainRules: String, anchorRules: String) -> KillSwitchHealth {
        var missing: [KillSwitchHealth.Missing] = []
        if !info.contains("Status: Enabled") {
            missing.append(.pfDisabled)
        }
        let mainLinked = mainRules.components(separatedBy: .newlines).contains { line in
            let s = line.trimmingCharacters(in: .whitespaces)
            return s == "anchor \"nukero\"" || s.hasPrefix("anchor \"nukero\" ")
        }
        if !mainLinked {
            missing.append(.anchorNotLinked)
        }
        let killSwitchLoaded = anchorRules.components(separatedBy: .newlines).contains {
            $0.trimmingCharacters(in: .whitespaces) == "block return out quick all"
        }
        if !killSwitchLoaded {
            missing.append(.anchorRulesMissing)
        }
        return missing.isEmpty ? .armed : .disarmed(missing)
    }

    /// Parse `ifconfig` output and return `(ipv4List, ipv6List)` for physical/non-tunnel interfaces.
    public static func extractNonTunnelInterfaceIPs(_ ifconfigOutput: String) -> (ipv4: [String], ipv6: [String]) {
        var ipv4s: [String] = []
        var ipv6s: [String] = []
        var currentIface = ""

        for rawLine in ifconfigOutput.components(separatedBy: .newlines) {
            if let first = rawLine.first, !first.isWhitespace {
                currentIface = rawLine.split(separator: ":", maxSplits: 1).first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
                continue
            }
            if currentIface.isEmpty || currentIface.hasPrefix("lo") || currentIface.hasPrefix("utun") {
                continue
            }

            let stripped = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.hasPrefix("inet ") {
                let parts = stripped.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2 {
                    let rawIP = String(parts[1])
                    if isNonLoopbackIPv4(rawIP) && !ipv4s.contains(rawIP) {
                        ipv4s.append(rawIP)
                    }
                }
            } else if stripped.hasPrefix("inet6 ") {
                let parts = stripped.split(whereSeparator: \.isWhitespace)
                if parts.count >= 2 {
                    let rawIP = String(parts[1]).split(separator: "%", maxSplits: 1).first.map(String.init) ?? ""
                    if isNonLoopbackNonLinkLocalIPv6(rawIP) && !ipv6s.contains(rawIP) {
                        ipv6s.append(rawIP)
                    }
                }
            }
        }
        return (ipv4s, ipv6s)
    }

    private static func extractNonTunnelInterfaceIPsNative() -> (ipv4s: [String], ipv6s: [String])? {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else { return nil }
        defer { freeifaddrs(first) }
        var ipv4s: [String] = []
        var ipv6s: [String] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let ifa = current.pointee
            if let namePtr = ifa.ifa_name, let addrPtr = ifa.ifa_addr {
                let name = String(cString: namePtr)
                if name != "lo0" && name != "utun99" {
                    let family = Int32(addrPtr.pointee.sa_family)
                    if family == AF_INET {
                        var sin = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
                        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                        if inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                            let ip = String(cString: buf)
                            if isNonLoopbackIPv4(ip) && !ipv4s.contains(ip) {
                                ipv4s.append(ip)
                            }
                        }
                    } else if family == AF_INET6 {
                        var sin6 = addrPtr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
                        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                        if inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil {
                            let ip = String(cString: buf)
                            if isNonLoopbackNonLinkLocalIPv6(ip) && !ipv6s.contains(ip) {
                                ipv6s.append(ip)
                            }
                        }
                    }
                }
            }
            cursor = ifa.ifa_next
        }
        return (ipv4s, ipv6s)
    }

    /// Best-effort kill of existing PF states on physical interfaces (preserving `lo0` and `utun99`).
    public static func killNonTunnelPFStates(runner: CommandRunner = BoundedProcess()) {
        let ipv4s: [String]
        let ipv6s: [String]
        if runner is BoundedProcess, let native = extractNonTunnelInterfaceIPsNative() {
            ipv4s = native.ipv4s
            ipv6s = native.ipv6s
        } else {
            let res = runner.run(ifconfig, [], timeout: 5.0)
            guard res.succeeded else { return }
            (ipv4s, ipv6s) = extractNonTunnelInterfaceIPs(res.stdout)
        }

        if runner.allowsConcurrentCommands && (ipv4s.count + ipv6s.count) > 1 {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            for ip in ipv4s {
                group.enter()
                queue.async {
                    _ = runner.run(pfctl, ["-k", ip], timeout: 3.0)
                    _ = runner.run(pfctl, ["-k", "0.0.0.0/0", "-k", ip], timeout: 3.0)
                    group.leave()
                }
            }
            for ip in ipv6s {
                group.enter()
                queue.async {
                    _ = runner.run(pfctl, ["-k", ip], timeout: 3.0)
                    _ = runner.run(pfctl, ["-k", "::/0", "-k", ip], timeout: 3.0)
                    group.leave()
                }
            }
            group.wait()
        } else {
            for ip in ipv4s {
                _ = runner.run(pfctl, ["-k", ip], timeout: 3.0)
                _ = runner.run(pfctl, ["-k", "0.0.0.0/0", "-k", ip], timeout: 3.0)
            }
            for ip in ipv6s {
                _ = runner.run(pfctl, ["-k", ip], timeout: 3.0)
                _ = runner.run(pfctl, ["-k", "::/0", "-k", ip], timeout: 3.0)
            }
        }
    }

    /// Replace or flush the `<gid888_lan_allow>` PF table inside anchor `nukero`.
    @discardableResult
    public static func syncLanAllowTable(ips: [String], runner: CommandRunner = BoundedProcess()) -> Bool {
        if ips.isEmpty {
            return runner.runPrivileged(pfctl, ["-a", "nukero", "-t", lanAllowTable, "-T", "flush"], timeout: 5.0).succeeded
        }
        return runner.runPrivileged(pfctl, ["-a", "nukero", "-t", lanAllowTable, "-T", "replace"] + ips, timeout: 5.0).succeeded
    }

    /// Read active IPs currently loaded in `<gid888_lan_allow>`.
    public static func readLanAllowTable(runner: CommandRunner = BoundedProcess()) -> [String] {
        let res = runner.runPrivileged(pfctl, ["-a", "nukero", "-t", lanAllowTable, "-T", "show"], timeout: 5.0)
        guard res.succeeded else { return [] }
        return res.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && LanAllowValidator.isValidRFC1918HostIP($0) }
    }

    private static func isNonLoopbackIPv4(_ raw: String) -> Bool {
        var addr = in_addr()
        guard inet_pton(AF_INET, raw, &addr) == 1 else { return false }
        let hostOrder = UInt32(bigEndian: addr.s_addr)
        // Loopback is 127.0.0.0/8
        return (hostOrder >> 24) != 127
    }

    private static func isNonLoopbackNonLinkLocalIPv6(_ raw: String) -> Bool {
        var addr = in6_addr()
        guard inet_pton(AF_INET6, raw, &addr) == 1 else { return false }
        let bytes = withUnsafeBytes(of: &addr) { Array($0) }
        guard bytes.count == 16 else { return false }
        // ::1 (loopback)
        let isLoopback = bytes[0..<15].allSatisfy { $0 == 0 } && bytes[15] == 1
        if isLoopback { return false }
        // fe80::/10 (link-local)
        let isLinkLocal = bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80
        return !isLinkLocal
    }
}

/// Whether the PF kill-switch is in force in the kernel (`PFControl.killSwitchHealth`).
public enum KillSwitchHealth: Equatable, Sendable {
    /// What a disarmed kill-switch lacks, in check order.
    public enum Missing: String, Equatable, Sendable {
        case pfDisabled = "pf-disabled"
        case anchorNotLinked = "anchor-not-linked"
        case anchorRulesMissing = "anchor-rules-missing"
    }

    case armed
    case disarmed([Missing])
    /// `pfctl` itself failed or timed out: nothing is known, so nothing must be re-armed on it.
    case unknown(String)
}
