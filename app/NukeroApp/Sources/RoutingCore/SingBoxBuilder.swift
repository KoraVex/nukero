import CoreRuntime
import Darwin
import Foundation
import StateCore
import SysNetCore
import NukeroSchema

/// Compiles `rules.json` into fail-closed `sing-box.json`, validates via `nukero-singbox check`,
/// atomically applies rules with `.bak` rollback, and implements `internal render-configs`.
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
        paths: NukeroPaths = .system
    ) throws -> JSONValue {
        let cleanedRelayIPs = relayIPs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        let secret = apiSecret ?? ApiSecretStore.getOrCreate(paths: paths)
        let obj = rules.objectValue ?? [:]
        let apps = obj["apps"]?.arrayValue ?? []
        let presets = obj["presets"]?.objectValue ?? [:]
        let rawIPRules = (obj["ipRules"]?.arrayValue ?? []).compactMap(\.objectValue)
        let compiledIPRules = try IPRules.compile(rawRules: rawIPRules, relayIPs: cleanedRelayIPs)
        let groupedIPRules = IPRules.groupAdjacent(compiledIPRules)

        let ruDirectEnabled = DomainRules.boolPreset(presets, key: "ruDirect", defaultValue: true)
        let blockAdsEnabled = DomainRules.boolPreset(presets, key: "blockAds", defaultValue: false)
        let availableRu = RulesetStore.availableRuRulesets(paths: paths)
        let availableAds = RulesetStore.availableAdsRuleset(paths: paths)
        let useBundledRuGeosite = ruDirectEnabled && availableRu.geosite != nil

        let compiledDomains = DomainRules.compile(rules: rules, includeBuiltinRuPreset: !useBundledRuGeosite)

        var ruleSets: [JSONValue] = []
        if ruDirectEnabled, let gs = availableRu.geosite {
            ruleSets.append(.object([
                "tag": .string(gs.tag),
                "type": .string("local"),
                "format": .string("binary"),
                "path": .string(gs.path),
            ]))
        }
        if ruDirectEnabled, let gi = availableRu.geoip {
            ruleSets.append(.object([
                "tag": .string(gi.tag),
                "type": .string("local"),
                "format": .string("binary"),
                "path": .string(gi.path),
            ]))
        }
        if blockAdsEnabled, let ads = availableAds {
            ruleSets.append(.object([
                "tag": .string(ads.tag),
                "type": .string("local"),
                "format": .string("binary"),
                "path": .string(ads.path),
            ]))
        }

        // 1. DNS routing rules (grouped only for adjacent entries sharing (kind, val, isUser))
        struct DNSBatchKey: Equatable {
            let kind: String
            let val: String
            let isUser: Bool
        }

        // Block AAAA / IPv6 DNS queries first so IPv6 lookups never hit DoH servers or rule_sets.
        var dnsRules: [JSONValue] = [
            .object([
                "query_type": .array([.string("AAAA")]),
                "action": .string("reject"),
            ]),
        ]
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

        // Bundled rule-set DNS rules (always BELOW user domain rules)
        if blockAdsEnabled, let ads = availableAds {
            dnsRules.append(.object([
                "rule_set": .array([.string(ads.tag)]),
                "action": .string("reject"),
            ]))
        }
        if ruDirectEnabled, let gs = availableRu.geosite {
            dnsRules.append(.object([
                "rule_set": .array([.string(gs.tag)]),
                "server": .string("dns-direct"),
            ]))
        }

        // 2. Route rules
        var routeRules: [JSONValue] = [
            .object(["port": .int(53), "action": .string("hijack-dns")]),
            .object(["action": .string("sniff"), "timeout": .string("100ms")]),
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

        func appendDomainRules(_ entries: [CompiledDomainRule]) {
            struct RouteBatchKey: Equatable {
                let kind: String
                let val: String
            }
            var curKey: RouteBatchKey? = nil
            var curBatch: [String] = []

            func flushBatch() {
                if let key = curKey, !curBatch.isEmpty {
                    routeRules.append(.object([
                        "domain_suffix": .array(curBatch.map(JSONValue.string)),
                        key.kind: .string(key.val),
                    ]))
                }
                curKey = nil
                curBatch = []
            }

            for entry in entries {
                let key: RouteBatchKey
                if entry.action == "block" {
                    key = RouteBatchKey(kind: "action", val: "reject")
                } else {
                    let outbound = entry.action == "proxy" ? "xray-upstream" : "direct"
                    key = RouteBatchKey(kind: "outbound", val: outbound)
                }
                if key != curKey {
                    flushBatch()
                    curKey = key
                }
                curBatch.append(entry.domain)
            }
            flushBatch()
        }

        // Blocked domains (and the narrower exceptions inside them) sit ABOVE app rules: a block is stronger
        // than a per-app exception. Specificity order is preserved inside each group.
        let (domainsAboveApps, domainsBelowApps) = DomainRules.splitForBlockPrecedence(compiledDomains)
        appendDomainRules(domainsAboveApps)

        // App rules by process_path_regex (for .app bundles) or exact process_path (for CLI binaries),
        // grouped for adjacent entries sharing match type and action.
        struct AppBatchKey: Equatable {
            let matchField: String
            let actionKey: String
            let actionVal: String
        }
        var curAppKey: AppBatchKey? = nil
        var curAppPatterns: [String] = []

        func flushAppBatch() {
            if let key = curAppKey, !curAppPatterns.isEmpty {
                routeRules.append(.object([
                    key.matchField: .array(curAppPatterns.map(JSONValue.string)),
                    key.actionKey: .string(key.actionVal),
                ]))
            }
            curAppKey = nil
            curAppPatterns = []
        }

        for appItem in apps {
            guard let appObj = appItem.objectValue else { continue }
            if case .bool(false)? = appObj["enabled"] { continue }
            var bp = (appObj["bundlePath"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            while bp.hasSuffix("/") { bp.removeLast() }
            guard !bp.isEmpty else { continue }
            let action = appObj["action"]?.stringValue ?? "proxy"

            let matchField: String
            let pattern: String
            if bp.hasSuffix(".app") {
                matchField = "process_path_regex"
                pattern = "^\(escapePythonRegex(bp))/.*"
            } else {
                matchField = "process_path"
                pattern = bp
            }
            let actionKey = action == "block" ? "action" : "outbound"
            let actionVal = action == "block" ? "reject" : (action == "proxy" ? "xray-upstream" : "direct")
            let key = AppBatchKey(matchField: matchField, actionKey: actionKey, actionVal: actionVal)
            if key != curAppKey {
                flushAppBatch()
                curAppKey = key
            }
            curAppPatterns.append(pattern)
        }
        flushAppBatch()

        // Remaining domain rules (same specificity-sorted order as dns.rules)
        appendDomainRules(domainsBelowApps)

        // IP/CIDR rules (after app & domain rules, before rule-sets and udpProxy reject)
        for group in groupedIPRules {
            if group.action == "block" {
                routeRules.append(.object([
                    "ip_cidr": .array(group.cidrs.map(JSONValue.string)),
                    "action": .string("reject"),
                ]))
            } else {
                let outbound = group.action == "proxy" ? "xray-upstream" : "direct"
                routeRules.append(.object([
                    "ip_cidr": .array(group.cidrs.map(JSONValue.string)),
                    "outbound": .string(outbound),
                ]))
            }
        }

        // Bundled rule-set route rules (always BELOW user domain & IP rules)
        if blockAdsEnabled, let ads = availableAds {
            routeRules.append(.object([
                "rule_set": .array([.string(ads.tag)]),
                "action": .string("reject"),
            ]))
        }
        if ruDirectEnabled {
            var ruTags: [JSONValue] = []
            if let gs = availableRu.geosite { ruTags.append(.string(gs.tag)) }
            if let gi = availableRu.geoip { ruTags.append(.string(gi.tag)) }
            if !ruTags.isEmpty {
                routeRules.append(.object([
                    "rule_set": .array(ruTags),
                    "outbound": .string("direct"),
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
                "server": .string(NukeroConstants.loopbackHost),
                "server_port": .int(Int64(NukeroConstants.socksPort)),
                "version": .string("5"),
            ]),
            .object([
                "type": .string("direct"),
                "tag": .string("direct"),
            ]),
        ]

        let dnsObj = obj["dns"]?.objectValue ?? [:]
        let remoteDNS = try buildDoHServer(
            tag: "dns-remote",
            config: dnsObj["remote"]?.objectValue,
            defaultPreset: "cloudflare",
            detour: "xray-upstream"
        )
        let directDNS = try buildDoHServer(
            tag: "dns-direct",
            config: dnsObj["direct"]?.objectValue,
            defaultPreset: "yandex",
            detour: nil
        )

        var routeObj: [String: JSONValue] = [
            "default_domain_resolver": .string("dns-remote"),
            "auto_detect_interface": .bool(true),
            "find_process": .bool(true),
            "rules": .array(routeRules),
            "final": .string("xray-upstream"),
        ]
        if !ruleSets.isEmpty {
            routeObj["rule_set"] = .array(ruleSets)
        }

        let cfg: JSONValue = .object([
            "log": .object([
                "level": .string("warn"),
                "timestamp": .bool(true),
            ]),
            "dns": .object([
                "servers": .array([remoteDNS, directDNS]),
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
            "route": .object(routeObj),
            "experimental": .object([
                "clash_api": .object([
                    "external_controller": .string("\(NukeroConstants.loopbackHost):\(NukeroConstants.clashApiPort)"),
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

    /// Validate a sing-box JSON config file via `nukero-singbox check -c <path>`.
    public static func validateConfigFile(
        configPath: String,
        paths: NukeroPaths = .system,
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
        paths: NukeroPaths = .system,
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
        paths: NukeroPaths = .system,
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
        paths: NukeroPaths = .system,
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
            _ = runner.run(Launchctl.binary, ["kickstart", "-k", "system/com.nukero.singbox"], timeout: 15.0)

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
                _ = runner.run(Launchctl.binary, ["kickstart", "-k", "system/com.nukero.singbox"], timeout: 10.0)
                throw RoutingError.message("sing-box failed health check after rules update; rolled back to .bak")
            }
        }

        let dns = SystemDNS(
            runner: runner,
            managedServer: NukeroConstants.managedDNSServer,
            backupPath: paths.dnsBackupPath
        )
        dns.flushCache()
    }

    /// Root-only `nukero internal render-configs` (replaces `install.sh` Python block):
    /// renders `sing-box.json` (0600), writes `pf.egress.conf` when relay IPs exist, and syncs `active_server.json`.
    public static func renderConfigs(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) throws {
        let (rules, _) = readRules(paths: paths, createIfMissing: false)
        let (ips, port) = RelayEndpointResolver.getActiveRelayEndpoint(paths: paths, prober: prober)
        let cfg = try buildConfig(rules: rules, relayIPs: ips, paths: paths)
        let data = try cfg.encodeData(pretty: true, sortedKeys: false)
        try AtomicFile.write(data, to: paths.singboxConfPath, mode: 0o600)
        if !ips.isEmpty {
            let portRange = RelayEndpointResolver.getActiveRelayPortRange(paths: paths)
            let egressRes = PFEgress.apply(
                ips: ips,
                port: String(port),
                udpPortRange: portRange,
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

    /// Builds a strict `type: "https"` DoH server entry (ADR 0006: no h3/quic).
    /// Custom servers require an IPv4 literal address, port 1..65535, and `/`-prefixed path.
    public static func buildDoHServer(
        tag: String,
        config: [String: JSONValue]?,
        defaultPreset: String,
        detour: String?
    ) throws -> JSONValue {
        let preset = (config?["preset"]?.stringValue ?? defaultPreset)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        let serverIP: String
        let port: Int
        let path: String
        let serverName: String?

        switch preset {
        case "cloudflare":
            serverIP = "1.1.1.1"
            port = 443
            path = "/dns-query"
            serverName = detour == nil ? "cloudflare-dns.com" : nil
        case "quad9":
            serverIP = "9.9.9.9"
            port = 443
            path = "/dns-query"
            serverName = "dns.quad9.net"
        case "google":
            serverIP = "8.8.8.8"
            port = 443
            path = "/dns-query"
            serverName = "dns.google"
        case "adguard":
            serverIP = "94.140.14.14"
            port = 443
            path = "/dns-query"
            serverName = "dns.adguard-dns.com"
        case "yandex":
            serverIP = "77.88.8.8"
            port = 443
            path = "/dns-query"
            serverName = "common.dot.dns.yandex.net"
        case "custom":
            let rawIP = (config?["server"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            var v4 = in_addr()
            guard inet_pton(AF_INET, rawIP, &v4) == 1 else {
                throw RoutingError.message("Custom DoH server '\(rawIP)' must be a valid IPv4 literal")
            }
            let rawPort = config?["port"]?.intValue ?? 443
            guard (1...65535).contains(rawPort) else {
                throw RoutingError.message("Custom DoH port \(rawPort) out of range (1..65535)")
            }
            let rawPath = (config?["path"]?.stringValue ?? "/dns-query").trimmingCharacters(in: .whitespacesAndNewlines)
            guard rawPath.hasPrefix("/"), !rawPath.contains(where: \.isWhitespace) else {
                throw RoutingError.message("Custom DoH path must start with '/' and contain no whitespace")
            }
            let rawSNI = (config?["serverName"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            serverIP = rawIP
            port = rawPort
            path = rawPath
            serverName = rawSNI.isEmpty ? nil : rawSNI
        default:
            throw RoutingError.message("Unsupported DoH preset '\(preset)' for \(tag)")
        }

        var entry: [String: JSONValue] = [
            "tag": .string(tag),
            "type": .string("https"),
            "server": .string(serverIP),
            "path": .string(path),
        ]
        if port != 443 || serverName != nil {
            entry["server_port"] = .int(Int64(port))
        }
        if let serverName {
            entry["tls"] = .object([
                "enabled": .bool(true),
                "server_name": .string(serverName),
            ])
        }
        if let detour {
            entry["detour"] = .string(detour)
        }
        return .object(entry)
    }
}
