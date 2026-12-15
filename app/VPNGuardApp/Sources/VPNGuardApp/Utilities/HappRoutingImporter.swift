import Foundation
import VPNGuardSchema

/// Converts a Happ routing profile (the JSON inside `happ://routing/add|onadd/<base64>`, or a
/// `.json` file with the same keys) into a VPNGuard rule profile the user reviews before saving.
///
/// The conversion is faithful only where VPNGuard has the same meaning, and reports everything
/// else instead of approximating it silently:
/// - Domain lists (`DirectSites`, `ProxySites`, `BlockSites`) become domain rules (`domain:` and
///   plain hosts as suffixes; `full:` widened to the host with its subdomains). `regexp:`,
///   `keyword:` and `ext:` matchers have no equivalent and are skipped.
/// - `geosite:`/`geoip:` lists map onto bundled rule-sets only: Russian sites and IPs → «Сервисы
///   РФ напрямую», ad lists → «Блокировка рекламы»; `geoip:private` already bypasses the tunnel.
///   VPNGuard never downloads the profile's own geo files.
/// - IPv4 lists become IP rules. Private, link-local, multicast and broadcast ranges already
///   bypass the tunnel and are not copied; `direct` wider than `/8` is refused like in the editor.
/// - `GlobalProxy: false` («everything direct except the list») is never applied: unmatched
///   traffic always goes through the tunnel (fail-closed).
/// - DNS: only DNS-over-HTTPS maps (known providers by host, otherwise a custom IPv4 server).
///   `DnsHosts`, `FakeDNS` and `DomainStrategy` are ignored.
/// App rules and the QUIC/UDP presets are machine settings and are kept from the current rules.
public enum HappRoutingImporter {
    public static let maxEntriesPerList = 2000
    public static let maxNameLength = 64

    public enum Issue: Equatable, Sendable {
        case globalProxyOff
        case remoteDNSNotMapped(String)
        case directDNSNotMapped(String)
        case dnsHostsIgnored(Int)
        case fakeDNSIgnored
        case listTruncated(String)
    }

    public struct Result: Equatable, Sendable {
        public var name: String
        public var rules: UserRules
        /// `happ://routing/onadd/…`: the provider meant the profile to be selected right away.
        public var activate: Bool
        public var domainRules: Int
        public var ipRules: Int
        /// Entries copied but widened (`full:host` → host with subdomains).
        public var widenedEntries: [String]
        /// Entries that already bypass the tunnel (`geoip:private`, RFC1918, multicast, ...).
        public var alreadyBypassed: [String]
        /// Entries with no VPNGuard equivalent, as written in the profile.
        public var skippedEntries: [String]
        public var enabledPresets: [String]
        public var issues: [Issue]
    }

    public enum ImportError: Error, Equatable, LocalizedError {
        case notAProfile
        case tooLarge
        case empty

        public var errorDescription: String? {
            switch self {
            case .notAProfile: return L("Это не профиль маршрутизации Happ")
            case .tooLarge: return L("Профиль маршрутизации слишком большой")
            case .empty: return L("В профиле нет правил, которые можно перенести")
            }
        }
    }

    /// Accepts a `happ://routing/add|onadd/…` link or the profile JSON itself.
    public static func convert(
        _ input: String,
        base: UserRules,
        isValidDomain: (String) -> Bool = { RulesStore.isValidDomainHost($0) }
    ) throws -> Result {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count <= HappLink.maxBytes else { throw ImportError.tooLarge }
        var json = trimmed
        var activate = false
        if HappLink.isHappLink(trimmed) {
            guard case .routing(let body, let onAdd)? = HappLink.parse(trimmed) else { throw ImportError.notAProfile }
            json = body
            activate = onAdd
        }
        guard let parsed = try? JSONValue.parse(string: json), let raw = parsed.objectValue else {
            throw ImportError.notAProfile
        }
        // Happ writes keys in PascalCase; older profiles differ in case (`RemoteDns`).
        var obj: [String: JSONValue] = [:]
        for (k, v) in raw { obj[k.lowercased()] = v }
        let profileKeys = ["directsites", "proxysites", "blocksites", "directip", "proxyip", "blockip", "globalproxy", "remotednstype", "remotedns"]
        guard profileKeys.contains(where: { obj[$0] != nil }) else { throw ImportError.notAProfile }

        var result = Result(
            name: cleanName(obj["name"]?.stringValue),
            rules: base,
            activate: activate,
            domainRules: 0,
            ipRules: 0,
            widenedEntries: [],
            alreadyBypassed: [],
            skippedEntries: [],
            enabledPresets: [],
            issues: []
        )

        var ruDirect = false
        var blockAds = false
        // Same host in several lists: block > proxy > direct (fail-safe, like the backend tie-break).
        var domains: [String: RuleAction] = [:]
        var domainOrder: [String] = []
        var ips: [String: RuleAction] = [:]
        var ipOrder: [String] = []

        func stronger(_ a: RuleAction, than b: RuleAction) -> Bool {
            let rank: [RuleAction: Int] = [.block: 0, .proxy: 1, .direct: 2]
            return rank[a, default: 1] < rank[b, default: 1]
        }

        func entries(_ key: String) -> [String] {
            let all = (obj[key]?.arrayValue ?? []).compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            if all.count > maxEntriesPerList { result.issues.append(.listTruncated(key)) }
            return Array(all.prefix(maxEntriesPerList))
        }

        for (key, action) in [("directsites", RuleAction.direct), ("proxysites", .proxy), ("blocksites", .block)] {
            for entry in entries(key) {
                let lower = entry.lowercased()
                if lower.hasPrefix("geosite:") {
                    let tag = String(lower.dropFirst("geosite:".count))
                    if action == .direct, ["ru", "category-ru"].contains(tag) {
                        ruDirect = true
                    } else if action == .block, ["category-ads-all", "category-ads"].contains(tag) {
                        blockAds = true
                    } else if action == .direct, tag == "private" {
                        result.alreadyBypassed.append(entry)
                    } else {
                        result.skippedEntries.append(entry)
                    }
                    continue
                }
                var host = lower
                var widened = false
                if host.hasPrefix("domain:") {
                    host = String(host.dropFirst("domain:".count))
                } else if host.hasPrefix("full:") {
                    host = String(host.dropFirst("full:".count))
                    widened = true
                } else if host.contains(":") {
                    // regexp:, keyword:, ext:, dotless: — no equivalent.
                    result.skippedEntries.append(entry)
                    continue
                }
                while host.hasPrefix("*.") { host.removeFirst(2) }
                while host.hasPrefix(".") && host.dropFirst().contains(".") { host.removeFirst() }
                if !host.isASCII, let ascii = try? IDNA.asciiHostname(host) { host = ascii.lowercased() }
                guard isValidDomain(host) else {
                    result.skippedEntries.append(entry)
                    continue
                }
                if widened { result.widenedEntries.append(entry) }
                if let existing = domains[host] {
                    if stronger(action, than: existing) { domains[host] = action }
                } else {
                    domains[host] = action
                    domainOrder.append(host)
                }
            }
        }

        for (key, action) in [("directip", RuleAction.direct), ("proxyip", .proxy), ("blockip", .block)] {
            for entry in entries(key) {
                let lower = entry.lowercased()
                if lower.hasPrefix("geoip:") {
                    let tag = String(lower.dropFirst("geoip:".count))
                    if action == .direct, tag == "ru" {
                        ruDirect = true
                    } else if action == .direct, tag == "private" {
                        result.alreadyBypassed.append(entry)
                    } else {
                        result.skippedEntries.append(entry)
                    }
                    continue
                }
                guard let parsedCIDR = IPRuleReachability.parseIPv4CIDR(lower) else {
                    // IPv6 (public IPv6 is blocked by PF anyway) or malformed.
                    result.skippedEntries.append(entry)
                    continue
                }
                let (network, prefix) = (parsedCIDR.network, parsedCIDR.prefix)
                if IPRuleReachability.bypassReason(network: network, prefix: prefix) != nil {
                    result.alreadyBypassed.append(entry)
                    continue
                }
                if action == .direct && prefix < 8 {
                    result.skippedEntries.append(entry)
                    continue
                }
                let cidr = "\(formatIPv4(network))/\(prefix)"
                if let existing = ips[cidr] {
                    if stronger(action, than: existing) { ips[cidr] = action }
                } else {
                    ips[cidr] = action
                    ipOrder.append(cidr)
                }
            }
        }

        result.rules.domains = domainOrder.map { DomainRule(domain: $0, action: domains[$0] ?? .proxy, enabled: true) }
        result.rules.ipRules = ipOrder.map { IPRule(cidr: $0, action: ips[$0] ?? .proxy, enabled: true) }
        result.domainRules = result.rules.domains.count
        result.ipRules = result.rules.ipRules.count
        result.rules.presets.ruDirect = ruDirect
        result.rules.presets.blockAds = blockAds
        if ruDirect { result.enabledPresets.append(L("Сервисы РФ напрямую")) }
        if blockAds { result.enabledPresets.append(L("Блокировка рекламы")) }

        if let global = boolValue(obj["globalproxy"]), !global {
            result.issues.append(.globalProxyOff)
        }

        let remote = mapDNS(
            type: obj["remotednstype"]?.stringValue,
            url: obj["remotednsdomain"]?.stringValue,
            ip: obj["remotednsip"]?.stringValue,
            known: ["cloudflare-dns.com": RemoteDNSPreset.cloudflare.rawValue,
                    "one.one.one.one": RemoteDNSPreset.cloudflare.rawValue,
                    "dns.google": RemoteDNSPreset.google.rawValue,
                    "dns.quad9.net": RemoteDNSPreset.quad9.rawValue,
                    "dns.adguard-dns.com": RemoteDNSPreset.adguard.rawValue,
                    "dns.adguard.com": RemoteDNSPreset.adguard.rawValue]
        )
        switch remote {
        case .mapped(let cfg): result.rules.dns.remote = cfg
        case .notMapped(let label): result.issues.append(.remoteDNSNotMapped(label))
        case .absent: break
        }
        let direct = mapDNS(
            type: obj["domesticdnstype"]?.stringValue,
            url: obj["domesticdnsdomain"]?.stringValue,
            ip: obj["domesticdnsip"]?.stringValue,
            known: ["cloudflare-dns.com": DirectDNSPreset.cloudflare.rawValue,
                    "one.one.one.one": DirectDNSPreset.cloudflare.rawValue,
                    "common.dot.dns.yandex.net": DirectDNSPreset.yandex.rawValue]
        )
        switch direct {
        case .mapped(let cfg): result.rules.dns.direct = cfg
        case .notMapped(let label): result.issues.append(.directDNSNotMapped(label))
        case .absent: break
        }

        let hostsCount = obj["dnshosts"]?.objectValue?.count ?? 0
        if hostsCount > 0 { result.issues.append(.dnsHostsIgnored(hostsCount)) }
        if boolValue(obj["fakedns"]) == true { result.issues.append(.fakeDNSIgnored) }

        guard result.domainRules + result.ipRules > 0 || ruDirect || blockAds else {
            throw ImportError.empty
        }
        return result
    }

    enum DNSMapping: Equatable {
        case mapped(DNSUpstreamConfig)
        case notMapped(String)
        case absent
    }

    static func mapDNS(type: String?, url: String?, ip: String?, known: [String: String]) -> DNSMapping {
        let kind = (type ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let address = (url ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let ipv4 = (ip ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if kind.isEmpty && address.isEmpty { return .absent }
        let label = [type, url, ip].compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        guard kind == "doh" || (kind.isEmpty && address.lowercased().hasPrefix("https://")) else {
            return .notMapped(label)
        }
        guard let comps = URLComponents(string: address), comps.scheme?.lowercased() == "https",
              let host = comps.host?.lowercased(), !host.isEmpty else {
            return .notMapped(label)
        }
        if let preset = known[host] { return .mapped(DNSUpstreamConfig(preset: preset)) }
        // Custom DoH needs an IPv4 literal (no plain-DNS bootstrap outside the tunnel).
        guard let parsed = IPRuleReachability.parseIPv4CIDR(ipv4), parsed.prefix == 32, !ipv4.contains("/") else {
            return .notMapped(label)
        }
        let port = comps.port ?? 443
        let path = comps.path.isEmpty ? "/dns-query" : comps.path
        guard (1...65535).contains(port), path.hasPrefix("/"), !path.contains(where: \.isWhitespace) else {
            return .notMapped(label)
        }
        return .mapped(DNSUpstreamConfig(
            preset: RemoteDNSPreset.custom.rawValue,
            server: ipv4,
            port: port,
            path: path,
            serverName: host
        ))
    }

    static func cleanName(_ raw: String?) -> String {
        let scalars = (raw ?? "").unicodeScalars.filter { s in
            !CharacterSet.controlCharacters.contains(s)
                && !(0x202A...0x202E).contains(s.value) && !(0x2066...0x2069).contains(s.value)
                && s.value != 0x200E && s.value != 0x200F && s.value != 0x061C
        }
        let name = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? L("Профиль из Happ") : String(name.prefix(maxNameLength))
    }

    static func boolValue(_ value: JSONValue?) -> Bool? {
        if let b = value?.boolValue { return b }
        switch value?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "true", "1": return true
        case "false", "0": return false
        default: return nil
        }
    }

    static func formatIPv4(_ value: UInt32) -> String {
        "\(value >> 24 & 0xFF).\(value >> 16 & 0xFF).\(value >> 8 & 0xFF).\(value & 0xFF)"
    }
}

private extension String {
    var isASCII: Bool { unicodeScalars.allSatisfy(\.isASCII) }
}
