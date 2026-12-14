import CoreRuntime
import Darwin
import Foundation
import StateCore
import SysNetCore
import VPNGuardSchema

/// Compiles `rules.json` into fail-closed `sing-box.json`, validates via `vpnguard-singbox check`,
/// atomically applies rules with `.bak` rollback, and implements `internal render-configs`.
/// Matches `src/vpnguard_core/routing.py` and `rules_commands.py` 1:1.
public enum SingBoxBuilder {
    public enum RoutingError: Error, Equatable, CustomStringConvertible {
        case message(String)

        public var description: String {
            if case .message(let text) = self { return text }
            return "Routing error"
        }
    }

    /// Characters escaped by Python 3.7+ `re.escape()` (`_special_chars_map`).
    private static let pythonRegexSpecials: Set<Character> = Set("()[]{}?*+-|^$\\.&~# \t\n\r\u{000B}\u{000C}")

    /// Exact equivalent of Python's `re.escape()` for `.app` bundle path regexes.
    public static func escapePythonRegex(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count + 8)
        for ch in text {
            if pythonRegexSpecials.contains(ch) {
                out.append("\\")
            }
            out.append(ch)
        }
        return out
    }

    /// Compile high-level rules into full sing-box JSON configuration (`JSONValue`).
    /// Strictly enforces fail-closed invariants (`route.final == "xray-upstream"`, `reject` actions,
    /// `log.level == "warn"`, no unconditional `direct` catch-all).
    public static func buildConfig(
        rules: JSONValue,
        relayIPs: [String] = [],
        apiSecret: String? = nil,
        paths: VPNGuardPaths = .system
    ) throws -> JSONValue {
        let cleanedRelayIPs = relayIPs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let secret = apiSecret ?? ApiSecretStore.getOrCreate(paths: paths)
        let obj = rules.objectValue ?? [:]
        let apps = obj["apps"]?.arrayValue ?? []
        let presets = obj["presets"]?.objectValue ?? [:]
        let compiledDomains = DomainRules.compile(rules: rules)

        // 1. DNS routing rules (grouped only for adjacent entries sharing (kind, val, isUser))
        struct DNSBatchKey: Equatable {
            let kind: String
            let val: String
            let isUser: Bool
        }

        var dnsRules: [JSONValue] = []
        var curKey: DNSBatchKey? = nil
        var curBatch: [String] = []

        func flushDNSBatch() {
            if let key = curKey, !curBatch.isEmpty {
                dnsRules.append(.object([
                    "domain_suffix": .array(curBatch.map(JSONValue.string)),
                    key.kind: .string(key.val),
                ]))
            }
            curKey = nil
            curBatch = []
        }

        for entry in compiledDomains {
            let kind: String
            let val: String
            if entry.action == "block" {
                kind = "action"
                val = "reject"
            } else if entry.action == "direct" {
                kind = "server"
                val = "dns-direct"
            } else {
                kind = "server"
                val = "dns-remote"
            }
            let key = DNSBatchKey(kind: kind, val: val, isUser: entry.isUser)
            if key != curKey {
                flushDNSBatch()
                curKey = key
            }
            curBatch.append(entry.domain)
        }
        flushDNSBatch()

        // Block AAAA / IPv6 DNS queries
        dnsRules.append(.object([
            "query_type": .array([.string("AAAA")]),
            "action": .string("reject"),
        ]))

        // 2. Route rules
        var routeRules: [JSONValue] = [
            .object(["action": .string("sniff")]),
            .object(["port": .int(53), "action": .string("hijack-dns")]),
            .object(["protocol": .string("dns"), "action": .string("hijack-dns")]),
        ]

        // Reject QUIC (UDP 443) globally before direct app/domain rules
        if DomainRules.boolPreset(presets, key: "blockQuic", defaultValue: true) {
            routeRules.append(.object([
                "port": .int(443),
                "network": .string("udp"),
                "action": .string("reject"),
            ]))
        }

        // Private IP Direct
        routeRules.append(.object([
            "ip_is_private": .bool(true),
            "outbound": .string("direct"),
        ]))

        // App rules by process_path_regex (for .app bundles) or exact process_path (for CLI binaries)
        for appItem in apps {
            guard let appObj = appItem.objectValue else { continue }
            if case .bool(false)? = appObj["enabled"] { continue }
            var bp = (appObj["bundlePath"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            while bp.hasSuffix("/") { bp.removeLast() }
            guard !bp.isEmpty else { continue }
            let action = appObj["action"]?.stringValue ?? "proxy"

            var ruleEntry: [String: JSONValue] = [:]
            if bp.hasSuffix(".app") {
                let escaped = escapePythonRegex(bp)
                ruleEntry["process_path_regex"] = .array([.string("^\(escaped)/.*")])
            } else {
                ruleEntry["process_path"] = .array([.string(bp)])
            }
            if action == "block" {
                ruleEntry["action"] = .string("reject")
            } else {
                ruleEntry["outbound"] = .string(action == "proxy" ? "xray-upstream" : "direct")
            }
            routeRules.append(.object(ruleEntry))
        }

        // Domain rules (same specificity-sorted order as dns.rules)
        for entry in compiledDomains {
            if entry.action == "block" {
                routeRules.append(.object([
                    "domain_suffix": .array([.string(entry.domain)]),
                    "action": .string("reject"),
                ]))
            } else {
                let outbound = entry.action == "proxy" ? "xray-upstream" : "direct"
                routeRules.append(.object([
                    "domain_suffix": .array([.string(entry.domain)]),
                    "outbound": .string(outbound),
                ]))
            }
        }

        // Non-direct UDP follows route.final into Xray's loopback SOCKS5 UDP ASSOCIATE unless udpProxy is off
        if !DomainRules.boolPreset(presets, key: "udpProxy", defaultValue: true) {
            routeRules.append(.object([
                "network": .string("udp"),
                "action": .string("reject"),
            ]))
        }

        var routeExclude: [JSONValue] = cleanedRelayIPs.map { ip in
            .string(ip.contains("/") ? ip : "\(ip)/32")
        }
        routeExclude.append(contentsOf: [
            .string("10.0.0.0/8"),
            .string("172.16.0.0/12"),
            .string("192.168.0.0/16"),
            .string("169.254.0.0/16"),
            .string("224.0.0.0/4"),
            .string("255.255.255.255/32"),
        ])

        let outbounds: [JSONValue] = [
            .object([
                "type": .string("socks"),
                "tag": .string("xray-upstream"),
                "server": .string(VPNGuardConstants.loopbackHost),
                "server_port": .int(Int64(VPNGuardConstants.socksPort)),
                "version": .string("5"),
            ]),
            .object([
                "type": .string("direct"),
                "tag": .string("direct"),
            ]),
        ]

        let cfg: JSONValue = .object([
            "log": .object([
                "level": .string("warn"),
                "timestamp": .bool(true),
            ]),
            "dns": .object([
                "servers": .array([
                    .object([
                        "tag": .string("dns-remote"),
                        "type": .string("https"),
                        "server": .string("1.1.1.1"),
                        "path": .string("/dns-query"),
                        "detour": .string("xray-upstream"),
                    ]),
                    .object([
                        "tag": .string("dns-direct"),
                        "type": .string("https"),
                        "server": .string("77.88.8.8"),
                        "server_port": .int(443),
                        "path": .string("/dns-query"),
                        "tls": .object([
                            "enabled": .bool(true),
                            "server_name": .string("common.dot.dns.yandex.net"),
                        ]),
                    ]),
                ]),
                "rules": .array(dnsRules),
                "final": .string("dns-remote"),
                "strategy": .string("ipv4_only"),
            ]),
            "inbounds": .array([
                .object([
                    "type": .string("tun"),
                    "tag": .string("tun-in"),
                    "interface_name": .string("utun99"),
                    "address": .array([.string("172.19.0.1/30")]),
                    "auto_route": .bool(true),
                    "strict_route": .bool(true),
                    "stack": .string("gvisor"),
                    "route_exclude_address": .array(routeExclude),
                ]),
            ]),
            "outbounds": .array(outbounds),
            "route": .object([
                "default_domain_resolver": .string("dns-remote"),
                "auto_detect_interface": .bool(true),
                "find_process": .bool(true),
                "rules": .array(routeRules),
                "final": .string("xray-upstream"),
            ]),
            "experimental": .object([
                "clash_api": .object([
                    "external_controller": .string("\(VPNGuardConstants.loopbackHost):\(VPNGuardConstants.clashApiPort)"),
                    "secret": .string(secret),
                ]),
            ]),
        ])

        // Fail-Closed invariant checks
        guard cfg["route"]?["final"]?.stringValue == "xray-upstream" else {
            throw RoutingError.message("Fail-Closed invariant violated: route.final must be xray-upstream")
        }
        let hasUpstream = outbounds.contains { $0["tag"]?.stringValue == "xray-upstream" }
        guard hasUpstream else {
            throw RoutingError.message("Fail-Closed invariant violated: missing xray-upstream outbound")
        }
        let hasUnconditionalDirect = routeRules.contains { r in
            guard let o = r.objectValue else { return false }
            return o["outbound"]?.stringValue == "direct" && o.count == 1
        }
        guard !hasUnconditionalDirect else {
            throw RoutingError.message("Fail-Closed invariant violated: unconditional direct catch-all rule detected")
        }

        return cfg
    }

    /// Validate a sing-box JSON config file via `vpnguard-singbox check -c <path>`.
    public static func validateConfigFile(
        configPath: String,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> (ok: Bool, error: String) {
        let checkBin = FileManager.default.isExecutableFile(atPath: paths.singboxBin)
            ? paths.singboxBin
            : "/usr/local/bin/sing-box"
        let res = runner.run(checkBin, ["check", "-c", configPath], timeout: 10.0)
        if res.succeeded {
            return (true, "")
        }
        let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return (false, err.isEmpty ? "sing-box check exited \(res.status)" : err)
    }

    /// Read `rules.json` (falling back to `DEFAULT_RULES`, optionally creating it if missing).
    public static func readRules(
        paths: VPNGuardPaths = .system,
        createIfMissing: Bool = false
    ) -> (rules: JSONValue, warning: String?) {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.rulesFilePath) {
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: paths.rulesFilePath))
                let parsed = try JSONValue.parse(data: data)
                return (parsed, nil)
            } catch {
                return (DomainRules.defaultRulesJSON(), "Failed reading \(paths.rulesFilePath): \(error)")
            }
        }
        let defaults = DomainRules.defaultRulesJSON()
        if createIfMissing {
            if let data = try? defaults.encodeData(pretty: true, sortedKeys: false) {
                try? AtomicFile.write(data, to: paths.rulesFilePath, mode: 0o644)
            }
        }
        return (defaults, nil)
    }

    /// Validate rules schema (`apps` + `domains`) and apply atomically under `StateLock` with `.bak` rollback.
    public static func applyRules(
        _ newRules: JSONValue,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) throws {
        guard let obj = newRules.objectValue, obj["apps"] != nil, obj["domains"] != nil else {
            throw RoutingError.message("Invalid rules format: must contain 'apps', 'domains', and optional 'presets'")
        }
        try StateLock.withLock(paths: paths) {
            try applyRulesLocked(newRules, paths: paths, runner: runner, prober: prober)
        }
    }

    /// Locked core of `rules apply` (callable directly in unit tests).
    public static func applyRulesLocked(
        _ newRules: JSONValue,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        pollIntervalSec: TimeInterval = 0.3
    ) throws {
        let (relayIPs, _) = RelayEndpointResolver.getActiveRelayEndpoint(paths: paths, prober: prober)
        let sbConfig = try buildConfig(rules: newRules, relayIPs: relayIPs, paths: paths)
        let sbData = try sbConfig.encodeData(pretty: true, sortedKeys: false)
        let rulesData = try newRules.encodeData(pretty: true, sortedKeys: false)

        let tmpSBPath = "\(paths.singboxConfPath).tmp_\(getpid())"
        defer {
            if FileManager.default.fileExists(atPath: tmpSBPath) {
                try? FileManager.default.removeItem(atPath: tmpSBPath)
            }
        }

        do {
            try AtomicFile.write(sbData, to: tmpSBPath, mode: 0o600)
        } catch {
            throw RoutingError.message("Failed writing temporary sing-box config: \(error)")
        }

        let (valid, validErr) = validateConfigFile(configPath: tmpSBPath, paths: paths, runner: runner)
        if !valid {
            throw RoutingError.message("sing-box validation rejected generated config: \(validErr)")
        }

        let fm = FileManager.default
        let prevRulesData = fm.contents(atPath: paths.rulesFilePath)
        let prevSBData = fm.contents(atPath: paths.singboxConfPath)

        if let prevRulesData {
            try AtomicFile.write(prevRulesData, to: "\(paths.rulesFilePath).bak", mode: 0o644)
        }
        if let prevSBData {
            try AtomicFile.write(prevSBData, to: "\(paths.singboxConfPath).bak", mode: 0o600)
        }

        try AtomicFile.write(rulesData, to: paths.rulesFilePath, mode: 0o644)
        if rename(tmpSBPath, paths.singboxConfPath) != 0 {
            throw RoutingError.message("Failed replacing sing-box config: errno \(errno)")
        }
        _ = chmod(paths.singboxConfPath, 0o600)

        let sbProc = DaemonStatusReader.getSingboxProcessStatus(runner: runner)
        if sbProc.running {
            LogRotation.rotateDaemonLogIfNeeded(path: paths.logSingboxPath)
            _ = runner.run(Launchctl.binary, ["kickstart", "-k", "system/com.vpnguard.singbox"], timeout: 15.0)

            var ready = false
            for _ in 0..<10 {
                if pollIntervalSec > 0 {
                    Thread.sleep(forTimeInterval: pollIntervalSec)
                }
                if DaemonStatusReader.getSingboxProcessStatus(runner: runner).running
                    && DaemonStatusReader.getUtunStatus(runner: runner).active {
                    ready = true
                    break
                }
            }

            if !ready {
                if let prevRulesData {
                    try? AtomicFile.write(prevRulesData, to: paths.rulesFilePath, mode: 0o644)
                }
                if let prevSBData {
                    try? AtomicFile.write(prevSBData, to: paths.singboxConfPath, mode: 0o600)
                }
                LogRotation.rotateDaemonLogIfNeeded(path: paths.logSingboxPath)
                _ = runner.run(Launchctl.binary, ["kickstart", "-k", "system/com.vpnguard.singbox"], timeout: 10.0)
                throw RoutingError.message("sing-box failed health check after rules update; rolled back to .bak")
            }
        }

        let dns = SystemDNS(
            runner: runner,
            managedServer: VPNGuardConstants.managedDNSServer,
            backupPath: paths.dnsBackupPath
        )
        dns.flushCache()
    }

    /// Root-only `vpnguard internal render-configs` (replaces `install.sh` Python block):
    /// renders `sing-box.json` (0600), writes `pf.egress.conf` when relay IPs exist, and syncs `active_server.json`.
    public static func renderConfigs(
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) throws {
        let (rules, _) = readRules(paths: paths, createIfMissing: false)
        let (ips, port) = RelayEndpointResolver.getActiveRelayEndpoint(paths: paths, prober: prober)
        let cfg = try buildConfig(rules: rules, relayIPs: ips, paths: paths)
        let data = try cfg.encodeData(pretty: true, sortedKeys: false)
        try AtomicFile.write(data, to: paths.singboxConfPath, mode: 0o600)
        if !ips.isEmpty {
            let egressRes = PFEgress.apply(
                ips: ips,
                port: String(port),
                file: paths.pfEgressFile,
                load: false,
                runner: runner
            )
            if !egressRes.ok {
                throw RoutingError.message("Failed writing pf.egress.conf: \(egressRes.message)")
            }
        }
        RelayEndpointResolver.syncActiveServerMetadata(paths: paths)
    }
}
