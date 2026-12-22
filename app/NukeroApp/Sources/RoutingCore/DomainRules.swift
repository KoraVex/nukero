import Foundation
import NukeroSchema

/// Specificity-sorted domain rule compiler and static policy routing explainer.
public struct CompiledDomainRule: Equatable, Sendable {
    public let domain: String
    public let action: String
    public let isUser: Bool

    public init(domain: String, action: String, isUser: Bool) {
        self.domain = domain
        self.action = action
        self.isUser = isUser
    }
}

public enum DomainRules {
    private static let actionRank: [String: Int] = [
        "block": 0,
        "proxy": 1,
        "direct": 2,
    ]

    /// Canonical `DEFAULT_RULES` as `JSONValue` (encoded from `RoutingDefaults.defaultRules`).
    public static func defaultRulesJSON() -> JSONValue {
        if let data = try? JSONEncoder().encode(RoutingDefaults.defaultRules),
           let parsed = try? JSONValue.parse(data: data) {
            return parsed
        }
        return .object([
            "apps": .array([]),
            "domains": .array([]),
            "presets": .object([
                "aiServicesProxy": .bool(true),
                "ruDirect": .bool(true),
                "blockQuic": .bool(true),
                "udpProxy": .bool(true),
            ]),
        ])
    }

    /// Compile user domain rules and enabled presets into a single specificity-sorted list.
    ///
    /// Order guarantees:
    /// 1. Higher DNS label specificity wins (e.g. `local.example.com` > `example.com` > `.ru`).
    /// 2. Explicit user rules take precedence over presets on equal label count.
    /// 3. Longer normalized suffix wins on equal label count and source.
    /// 4. Equal specificity/source breaks ties fail-safe: `block` > `proxy` > `direct`.
    public static func compile(rules: JSONValue, includeBuiltinRuPreset: Bool = true) -> [CompiledDomainRule] {
        let obj = rules.objectValue ?? [:]
        let domains = obj["domains"]?.arrayValue ?? []
        let presets = obj["presets"]?.objectValue ?? [:]

        struct Candidate {
            let negLabels: Int
            let sourceRank: Int
            let negNormLen: Int
            let actionRank: Int
            let norm: String
            let dom: String
            let action: String
            let isUser: Bool
        }

        var candidates: [Candidate] = []

        func addEntry(rawDom: String, rawAction: String, isUser: Bool) {
            let dom = rawDom.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !dom.isEmpty else { return }
            let action = actionRank[rawAction] != nil ? rawAction : "proxy"
            var norm = dom.lowercased()
            while norm.hasPrefix(".") {
                norm.removeFirst()
            }
            guard !norm.isEmpty else { return }
            let labels = norm.split(separator: ".").filter { !$0.isEmpty }.count
            let sourceRank = isUser ? 0 : 1
            let rank = actionRank[action] ?? 1
            candidates.append(Candidate(
                negLabels: -labels,
                sourceRank: sourceRank,
                negNormLen: -norm.unicodeScalars.count,
                actionRank: rank,
                norm: norm,
                dom: dom,
                action: action,
                isUser: isUser
            ))
        }

        for item in domains {
            guard let itemObj = item.objectValue else { continue }
            if case .bool(false)? = itemObj["enabled"] { continue }
            let rawDom = stringValueOrEmpty(itemObj["domain"])
            let rawAction = itemObj["action"].map(stringValueOrEmpty) ?? "proxy"
            addEntry(rawDom: rawDom, rawAction: rawAction, isUser: true)
        }

        let aiProxy = boolPreset(presets, key: "aiServicesProxy", defaultValue: true)
        if aiProxy {
            for dom in RoutingDefaults.aiProxyDomains {
                addEntry(rawDom: dom, rawAction: "proxy", isUser: false)
            }
        }

        let ruDirect = boolPreset(presets, key: "ruDirect", defaultValue: true)
        if ruDirect && includeBuiltinRuPreset {
            for dom in RoutingDefaults.ruDirectDomains {
                addEntry(rawDom: dom, rawAction: "direct", isUser: false)
            }
        }

        candidates.sort { a, b in
            if a.negLabels != b.negLabels { return a.negLabels < b.negLabels }
            if a.sourceRank != b.sourceRank { return a.sourceRank < b.sourceRank }
            if a.negNormLen != b.negNormLen { return a.negNormLen < b.negNormLen }
            if a.actionRank != b.actionRank { return a.actionRank < b.actionRank }
            return a.norm < b.norm
        }

        var compiled: [CompiledDomainRule] = []
        var seen = Set<String>()
        for c in candidates {
            if seen.contains(c.norm) { continue }
            seen.insert(c.norm)
            compiled.append(CompiledDomainRule(domain: c.dom, action: c.action, isUser: c.isUser))
        }
        return compiled
    }

    /// Splits the specificity-sorted list for route.rules: a blocked domain is stronger than an app
    /// exception, so `block` entries go above the app rules. Entries narrower than a block entry (its
    /// subdomains) travel with it, in the same relative order, so a broad block never shadows a narrower
    /// exception. Everything else keeps its place below the app rules.
    public static func splitForBlockPrecedence(_ entries: [CompiledDomainRule]) -> (aboveApps: [CompiledDomainRule], belowApps: [CompiledDomainRule]) {
        func norm(_ d: String) -> String {
            var n = d.lowercased()
            while n.hasPrefix(".") { n.removeFirst() }
            return n
        }
        var blockSet = Set<String>()
        for e in entries where e.action == "block" {
            blockSet.insert(norm(e.domain))
        }
        guard !blockSet.isEmpty else { return ([], entries) }

        func matchesBlock(_ normalized: String) -> Bool {
            if blockSet.contains(normalized) { return true }
            var idx = normalized.startIndex
            while let dot = normalized[idx...].firstIndex(of: ".") {
                let next = normalized.index(after: dot)
                if next < normalized.endIndex && blockSet.contains(String(normalized[next...])) {
                    return true
                }
                idx = next
            }
            return false
        }

        var above: [CompiledDomainRule] = []
        var below: [CompiledDomainRule] = []
        above.reserveCapacity(blockSet.count)
        below.reserveCapacity(entries.count)
        for e in entries {
            if e.action == "block" || matchesBlock(norm(e.domain)) {
                above.append(e)
            } else {
                below.append(e)
            }
        }
        return (above, below)
    }

    /// Extract normalized domain/host from a domain string or full URL (lowercase, no port/path/trailing dot).
    public static func normalizeExplainDomain(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return "" }

        if text.contains("://") || text.contains("/") || (text.contains(":") && !text.hasPrefix("[")) {
            let urlText = text.contains("://") ? text : "https://\(text)"
            guard let schemeRange = urlText.range(of: "://") else {
                return stripTrailingDots(text.lowercased())
            }
            var rest = urlText[schemeRange.upperBound...]
            if let cut = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) {
                rest = rest[..<cut]
            }
            // Strip userinfo@ if present
            if let at = rest.lastIndex(of: "@") {
                rest = rest[rest.index(after: at)...]
            }
            var host: String
            if rest.hasPrefix("[") {
                if let close = rest.firstIndex(of: "]") {
                    host = String(rest[rest.index(after: rest.startIndex)..<close])
                } else {
                    host = ""
                }
            } else if let colon = rest.firstIndex(of: ":") {
                host = String(rest[..<colon])
            } else {
                host = String(rest)
            }
            host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return stripTrailingDots(host)
        }

        return stripTrailingDots(text.lowercased())
    }

    /// Evaluate Static Policy (PF/GID + rules.json compiled via `compile(rules:)`) for a domain, URL, `.app`, or process.
    public static func explain(target: String, rules: JSONValue? = nil) -> JSONValue {
        let rawTarget = target.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeRules = rules ?? defaultRulesJSON()
        let apps = activeRules.objectValue?["apps"]?.arrayValue ?? []

        let pfLayers: JSONValue = .object([
            "normalSession": .string("utun99 -> sing-box (GID 890); direct LAN/plain DNS (port 53) blocked by PF"),
            "sandboxSession": .string("GID 888 (nukero run/browser) -> strictly loopback 127.0.0.1:18088/18089 (Xray GID 889); bypasses sing-box rules"),
        ])
        let staticNote = "Static Policy evaluation (PF + rules.json). Live runtime may differ due to sing-box protocol sniffing, private/GeoIP CIDR rules, or per-process rules."

        // 1. Check if target looks like an app/process or matches an app rule by name/path
        let lowerRaw = rawTarget.lowercased()
        var matchedAppRules: [JSONValue] = []
        for appItem in apps {
            guard let appObj = appItem.objectValue else { continue }
            if case .bool(false)? = appObj["enabled"] { continue }
            var bp = stringValueOrEmpty(appObj["bundlePath"]).trimmingCharacters(in: .whitespacesAndNewlines)
            while bp.hasSuffix("/") { bp.removeLast() }
            let name = stringValueOrEmpty(appObj["name"]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !bp.isEmpty else { continue }
            let bpBase = (bp as NSString).lastPathComponent.lowercased()
            if rawTarget == bp
                || lowerRaw == name.lowercased()
                || lowerRaw == bpBase
                || (bp.hasSuffix(".app") && rawTarget.hasPrefix(bp + "/")) {
                let action = appObj["action"]?.stringValue ?? "proxy"
                let outbound = action == "proxy" ? "xray-upstream" : (action == "direct" ? "direct" : "reject")
                matchedAppRules.append(.object([
                    "name": .string(name),
                    "bundlePath": .string(bp),
                    "action": .string(action),
                    "outbound": .string(outbound),
                    "matchType": .string(bp.hasSuffix(".app") ? "process_path_regex" : "process_path"),
                ]))
            }
        }

        let looksLikeApp = rawTarget.hasPrefix("/")
            || lowerRaw.hasSuffix(".app")
            || (!matchedAppRules.isEmpty && !rawTarget.contains("."))

        if looksLikeApp || !matchedAppRules.isEmpty {
            let winner = matchedAppRules.first
            let shadowed = matchedAppRules.count > 1 ? Array(matchedAppRules.dropFirst()) : []
            let outbound = winner?.objectValue?["outbound"]?.stringValue ?? "xray-upstream"
            let action = winner?.objectValue?["action"]?.stringValue ?? "proxy"
            return .object([
                "target": .string(rawTarget),
                "normalizedTarget": .string(rawTarget),
                "targetType": .string("app"),
                "policyMode": .string("static"),
                "note": .string(staticNote),
                "pfLayers": pfLayers,
                "winningRule": winner ?? .null,
                "shadowedRules": .array(shadowed),
                "fallback": .bool(winner == nil),
                "resolvedAction": .string(action),
                "resolvedOutbound": .string(outbound),
                "resolvedDns": .string("depends on destination domain (default: dns-remote)"),
            ])
        }

        // 2. Domain / URL evaluation using exact same compile(rules:) as SingBoxBuilder
        let normHost = normalizeExplainDomain(rawTarget)
        let compiled = compile(rules: activeRules)

        var matching: [JSONValue] = []
        if !normHost.isEmpty {
            for entry in compiled {
                var bare = entry.domain
                while bare.hasPrefix(".") { bare.removeFirst() }
                if !bare.isEmpty && (normHost == bare || normHost.hasSuffix("." + bare)) {
                    let outbound = entry.action == "proxy" ? "xray-upstream" : (entry.action == "direct" ? "direct" : "reject")
                    let dnsServer = entry.action == "block" ? "reject" : (entry.action == "direct" ? "dns-direct" : "dns-remote")
                    matching.append(.object([
                        "domain": .string(entry.domain),
                        "action": .string(entry.action),
                        "source": .string(entry.isUser ? "user" : "preset"),
                        "outbound": .string(outbound),
                        "dns": .string(dnsServer),
                    ]))
                }
            }
        }

        let winner = matching.first
        let shadowed = matching.count > 1 ? Array(matching.dropFirst()) : []
        let resolvedDNS = winner?.objectValue?["dns"]?.stringValue ?? "dns-remote"
        let hasIPRules = !(activeRules.objectValue?["ipRules"]?.arrayValue ?? []).isEmpty
        var warnings: [String] = []
        if resolvedDNS == "dns-remote" && hasIPRules {
            warnings.append("Domain resolves via dns-remote (foreign CDN IPs may not match direct/RU IP-CIDR rules)")
        }
        return .object([
            "target": .string(rawTarget),
            "normalizedTarget": .string(normHost),
            "targetType": .string("domain"),
            "policyMode": .string("static"),
            "note": .string(staticNote),
            "pfLayers": pfLayers,
            "winningRule": winner ?? .null,
            "shadowedRules": .array(shadowed),
            "fallback": .bool(winner == nil),
            "resolvedAction": .string(winner?.objectValue?["action"]?.stringValue ?? "proxy"),
            "resolvedOutbound": .string(winner?.objectValue?["outbound"]?.stringValue ?? "xray-upstream"),
            "resolvedDns": .string(resolvedDNS),
            "warnings": .array(warnings.map(JSONValue.string)),
        ])
    }

    static func boolPreset(_ presets: [String: JSONValue], key: String, defaultValue: Bool) -> Bool {
        guard let val = presets[key] else { return defaultValue }
        switch val {
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .null: return false
        case .string(let s): return !s.isEmpty
        default: return defaultValue
        }
    }

    private static func stringValueOrEmpty(_ value: JSONValue?) -> String {
        guard let value else { return "" }
        switch value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        case .bool(let b): return b ? "True" : "False"
        case .null: return "None"
        default: return ""
        }
    }

    private static func stripTrailingDots(_ text: String) -> String {
        var result = text
        while result.hasSuffix(".") {
            result.removeLast()
        }
        return result
    }
}
