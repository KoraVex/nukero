import CoreRuntime
import Darwin
import Foundation
import VPNGuardSchema

/// AmneziaWG / WireGuard `.conf` strict INI parser, `awg.json` builder, and `vpnguard-awg check` validator.
/// Error messages name keys/sections, never secret values.
public enum AWGConfig {
    public static let configVersion = 1
    public static let defaultMTU = 1280
    public static let listenSocks = "\(VPNGuardConstants.loopbackHost):\(VPNGuardConstants.socksPort)"
    public static let listenHttp = "\(VPNGuardConstants.loopbackHost):\(VPNGuardConstants.httpProxyPort)"
    public static let maxConfBytes = 64 * 1024
    private static let maxChainLen = 16 * 1024

    private static let ignoredInterfaceKeys: Set<String> = [
        "postup", "postdown", "preup", "predown", "saveconfig", "table", "fwmark", "listenport",
    ]
    private static let listKeys: Set<String> = ["address", "dns", "allowedips"]

    private static let uintKeys: [(iniKey: String, field: String, label: String, max: Int)] = [
        ("jc", "jc", "Jc", 128),
        ("jmin", "jmin", "Jmin", 1280),
        ("jmax", "jmax", "Jmax", 1280),
        ("s1", "s1", "S1", 65535),
        ("s2", "s2", "S2", 65535),
        ("s3", "s3", "S3", 65535),
        ("s4", "s4", "S4", 65535),
    ]

    private static let rangeKeys: [(iniKey: String, field: String, label: String)] = [
        ("h1", "h1", "H1"),
        ("h2", "h2", "H2"),
        ("h3", "h3", "H3"),
        ("h4", "h4", "H4"),
        ("contentpaddingaddition", "contentPaddingAddition", "ContentPaddingAddition"),
        ("rekeyaftertime", "rekeyAfterTime", "RekeyAfterTime"),
        ("rekeytimeout", "rekeyTimeout", "RekeyTimeout"),
        ("rejectaftertime", "rejectAfterTime", "RejectAfterTime"),
        ("keepalivetimeout", "keepaliveTimeout", "KeepaliveTimeout"),
        ("maxhandshakeattempts", "maxHandshakeAttempts", "MaxHandshakeAttempts"),
    ]

    private static let chainKeys: [(iniKey: String, field: String, label: String)] = [
        ("i1", "i1", "I1"),
        ("i2", "i2", "I2"),
        ("i3", "i3", "I3"),
        ("i4", "i4", "I4"),
        ("i5", "i5", "I5"),
    ]

    private static let boolKeys: [(iniKey: String, field: String, label: String)] = [
        ("randomtrailers", "randomTrailers", "RandomTrailers"),
        ("disablecookies", "disableCookies", "DisableCookies"),
    ]

    private static let interfaceKeys: Set<String> = {
        var set: Set<String> = ["privatekey", "address", "dns", "mtu", "headerprotectionkey"]
        for k in uintKeys { set.insert(k.iniKey) }
        for k in rangeKeys { set.insert(k.iniKey) }
        for k in chainKeys { set.insert(k.iniKey) }
        for k in boolKeys { set.insert(k.iniKey) }
        return set
    }()

    private static let peerKeys: Set<String> = [
        "publickey", "presharedkey", "endpoint", "allowedips", "persistentkeepalive",
    ]

    private static let interfaceHeaderRegex = try? NSRegularExpression(pattern: #"^\[\s*interface\s*\]$"#, options: [.caseInsensitive])
    private static let sectionRegex = try? NSRegularExpression(pattern: #"^\[\s*([A-Za-z]+)\s*\]$"#)
    private static let keyNameRegex = try? NSRegularExpression(pattern: #"^[A-Za-z0-9]+$"#)
    private static let rangeRegex = try? NSRegularExpression(pattern: #"^[0-9]{1,10}(-[0-9]{1,10})?$"#)
    private static let uintRegex = try? NSRegularExpression(pattern: #"^[0-9]{1,10}$"#)
    private static let portDigitsRegex = try? NSRegularExpression(pattern: #"^[0-9]{1,5}$"#)
    private static let hostnameRegex = try? NSRegularExpression(pattern: #"^(?=.{1,253}$)([A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z]{2,63}\.?$"#)

    private static func matches(_ regex: NSRegularExpression?, _ string: String) -> Bool {
        guard let regex else { return false }
        let ns = string as NSString
        return regex.firstMatch(in: string, range: NSRange(location: 0, length: ns.length)) != nil
    }

    /// True when the text starts (ignoring blank/comment lines) with an `[Interface]` header.
    public static func looksLikeAWGConf(_ text: String) -> Bool {
        for rawLine in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let stripped = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if stripped.isEmpty { continue }
            if let first = stripped.first, first == "#" || first == ";" { continue }
            return matches(interfaceHeaderRegex, stripped)
        }
        return false
    }

    private static func stripComment(_ line: String) -> String {
        if let idx = line.firstIndex(of: "#") {
            return String(line[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return line.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func parseSections(_ text: String) throws -> (interface: [String: [String]], peer: [String: [String]]) {
        guard text.utf8.count <= maxConfBytes else {
            throw ServerCoreError.message("Configuration is too large (limit 64 KiB)")
        }

        var interface: [String: [String]]? = nil
        var peer: [String: [String]]? = nil
        var currentName = ""

        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        for (idx, rawLine) in lines.enumerated() {
            let lineno = idx + 1
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            if let first = trimmed.first, first == "#" || first == ";" { continue }

            let ns = trimmed as NSString
            if let sectionRegex,
               let match = sectionRegex.firstMatch(in: trimmed, range: NSRange(location: 0, length: ns.length)),
               match.numberOfRanges >= 2 {
                let rawName = ns.substring(with: match.range(at: 1))
                let name = rawName.lowercased()
                if name == "interface" {
                    guard interface == nil else {
                        throw ServerCoreError.message("Duplicate [Interface] section")
                    }
                    interface = [:]
                } else if name == "peer" {
                    guard peer == nil else {
                        throw ServerCoreError.message("Only one [Peer] section is supported")
                    }
                    peer = [:]
                } else {
                    throw ServerCoreError.message("Unknown section [\(rawName)] on line \(lineno)")
                }
                currentName = name
                continue
            }

            let line = stripComment(trimmed)
            if line.isEmpty { continue }
            guard !currentName.isEmpty else {
                throw ServerCoreError.message("Line \(lineno) is outside of a section")
            }
            guard let eqIdx = line.firstIndex(of: "=") else {
                throw ServerCoreError.message("Line \(lineno) is not a 'Key = Value' pair")
            }
            let key = String(line[..<eqIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let value = String(line[line.index(after: eqIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, matches(keyNameRegex, key) else {
                throw ServerCoreError.message("Line \(lineno) is not a 'Key = Value' pair")
            }
            let lkey = key.lowercased()
            let sectionLabel = currentName == "interface" ? "Interface" : "Peer"
            let allowed = currentName == "interface" ? interfaceKeys.union(ignoredInterfaceKeys) : peerKeys
            guard allowed.contains(lkey) else {
                throw ServerCoreError.message("Unsupported key '\(key)' in [\(sectionLabel)]")
            }

            if currentName == "interface" {
                if interface?[lkey] != nil && !listKeys.contains(lkey) {
                    throw ServerCoreError.message("Duplicate key '\(key)' in [Interface]")
                }
                interface?[lkey, default: []].append(value)
            } else {
                if peer?[lkey] != nil && !listKeys.contains(lkey) {
                    throw ServerCoreError.message("Duplicate key '\(key)' in [Peer]")
                }
                peer?[lkey, default: []].append(value)
            }
        }

        guard let finalInterface = interface else {
            throw ServerCoreError.message("Missing [Interface] section")
        }
        guard let finalPeer = peer else {
            throw ServerCoreError.message("Missing [Peer] section")
        }
        return (finalInterface, finalPeer)
    }

    private static func single(_ section: [String: [String]], _ key: String) -> String {
        section[key]?.first ?? ""
    }

    private static func list(_ section: [String: [String]], _ key: String) -> [String] {
        var items: [String] = []
        for value in section[key] ?? [] {
            for part in value.split(separator: ",") {
                let s = part.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { items.append(s) }
            }
        }
        return items
    }

    private static func parseKey(_ field: String, _ value: String, optional: Bool = false) throws -> String {
        if value.isEmpty {
            if optional { return "" }
            throw ServerCoreError.message("\(field) is required")
        }
        // Strict standard base64 (not URL-safe) matching Python `base64.b64decode(value, validate=True)`
        guard isStrictStandardBase64(value),
              let raw = Data(base64Encoded: value),
              raw.count == 32 else {
            throw ServerCoreError.message("\(field) must be a base64-encoded 32-byte key")
        }
        return raw.base64EncodedString()
    }

    private static func isStrictStandardBase64(_ s: String) -> Bool {
        guard !s.isEmpty, s.count % 4 == 0 else { return false }
        var seenPad = false
        for b in s.utf8 {
            if b == UInt8(ascii: "=") {
                seenPad = true
                continue
            }
            if seenPad { return false }
            let ok = (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
                || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || b == UInt8(ascii: "+")
                || b == UInt8(ascii: "/")
            if !ok { return false }
        }
        return true
    }

    private static func parseUint(_ field: String, _ value: String, max: Int) throws -> Int {
        guard !value.isEmpty, matches(uintRegex, value), let num = Int(value) else {
            throw ServerCoreError.message("\(field) must be a non-negative integer")
        }
        guard num <= max else {
            throw ServerCoreError.message("\(field) must be in 0..\(max)")
        }
        return num
    }

    private static func parseRange(_ field: String, _ value: String) throws -> String {
        let compact = value.replacingOccurrences(of: " ", with: "")
        guard matches(rangeRegex, compact) else {
            throw ServerCoreError.message("\(field) must be 'N' or 'A-B'")
        }
        let parts = compact.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard let lo = UInt64(parts[0]), lo <= 0xFFFF_FFFF else {
            throw ServerCoreError.message("\(field) has an invalid range")
        }
        if parts.count == 2 {
            guard let hi = UInt64(parts[1]), hi <= 0xFFFF_FFFF, hi >= lo else {
                throw ServerCoreError.message("\(field) has an invalid range")
            }
        }
        return compact
    }

    private static func parseBool(_ field: String, _ value: String) throws -> Bool {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "on", "true", "yes", "1": return true
        case "off", "false", "no", "0": return false
        default: throw ServerCoreError.message("\(field) must be on/off")
        }
    }

    private static func parseChain(_ field: String, _ value: String) throws -> String {
        let chain = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard chain.count <= maxChainLen else {
            throw ServerCoreError.message("\(field) chain is too long")
        }
        guard chain.hasPrefix("<") && chain.hasSuffix(">") else {
            throw ServerCoreError.message("\(field) must be a <tag> chain")
        }
        return chain
    }

    private static func parseKeepalive(_ value: String) throws -> String {
        let lowered = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lowered.isEmpty || lowered == "off" || lowered == "0" {
            return ""
        }
        let compact = try parseRange("PersistentKeepalive", value)
        for part in compact.split(separator: "-") {
            guard let n = Int(part), n <= 65535 else {
                throw ServerCoreError.message("PersistentKeepalive must be in 0..65535")
            }
        }
        return compact
    }

    // MARK: - IPv4 / IPv6 helpers

    private static func parseIPv4HostOrder(_ text: String) -> UInt32? {
        var addr = in_addr()
        guard inet_pton(AF_INET, text, &addr) == 1 else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    private static func formatIPv4(_ hostOrder: UInt32) -> String {
        var addr = in_addr(s_addr: hostOrder.bigEndian)
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard inet_ntop(AF_INET, &addr, &buf, socklen_t(buf.count)) != nil else {
            return "0.0.0.0"
        }
        return String(cString: buf)
    }

    private static func isIPv6Literal(_ text: String) -> Bool {
        var addr = in6_addr()
        return inet_pton(AF_INET6, text, &addr) == 1
    }

    /// Split `host:port` (unicast IPv4 literal or DNS hostname; IPv6 rejected) and validate both.
    public static func parseEndpoint(_ value: String) throws -> (host: String, port: Int) {
        let endpoint = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if endpoint.hasPrefix("[") {
            throw ServerCoreError.message("Endpoint: IPv6 endpoints are not supported (IPv4 or a domain name is required)")
        }
        guard let colonIdx = endpoint.lastIndex(of: ":") else {
            throw ServerCoreError.message("Endpoint must be 'host:port'")
        }
        let host = String(endpoint[..<colonIdx])
        let portText = String(endpoint[endpoint.index(after: colonIdx)...])
        guard !host.isEmpty, matches(portDigitsRegex, portText), let port = Int(portText) else {
            throw ServerCoreError.message("Endpoint must be 'host:port'")
        }
        guard (1...65535).contains(port) else {
            throw ServerCoreError.message("Endpoint port must be in 1..65535")
        }

        if let v4 = parseIPv4HostOrder(host) {
            let isUnspecified = (v4 == 0)
            let isMulticast = ((v4 & 0xF000_0000) == 0xE000_0000)
            if isUnspecified || isMulticast {
                throw ServerCoreError.message("Endpoint host must be a unicast IPv4 address or a domain name")
            }
            return (formatIPv4(v4), port)
        }
        if isIPv6Literal(host) {
            throw ServerCoreError.message("Endpoint host must be a unicast IPv4 address or a domain name")
        }
        guard matches(hostnameRegex, host) else {
            throw ServerCoreError.message("Endpoint host must be an IPv4 address or a domain name")
        }
        var cleanHost = host.lowercased()
        while cleanHost.hasSuffix(".") { cleanHost.removeLast() }
        return (cleanHost, port)
    }

    /// Parse an AmneziaWG/WireGuard INI config into the canonical `awgConfig` dict (`JSONValue` object).
    public static func parseConf(
        _ text: String,
        dnsSubstitutions: [String: String]? = nil
    ) throws -> [String: JSONValue] {
        var source = text
        if let dnsSubstitutions {
            for (placeholder, replacement) in dnsSubstitutions {
                source = source.replacingOccurrences(of: placeholder, with: replacement)
            }
        }

        let (interface, peer) = try parseSections(source)

        // Address (IPv4 -> /32, IPv6 dropped)
        var addresses: [String] = []
        var seenAddr = Set<String>()
        for item in list(interface, "address") {
            let (ipStr, prefixStr): (String, String?)
            if let slashIdx = item.firstIndex(of: "/") {
                ipStr = String(item[..<slashIdx])
                prefixStr = String(item[item.index(after: slashIdx)...])
            } else {
                ipStr = item
                prefixStr = nil
            }
            if let v4 = parseIPv4HostOrder(ipStr) {
                if let p = prefixStr {
                    guard let pInt = Int(p), (0...32).contains(pInt), p.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                        throw ServerCoreError.message("Address must contain IP addresses with optional /prefix")
                    }
                }
                let entry = "\(formatIPv4(v4))/32"
                if seenAddr.insert(entry).inserted {
                    addresses.append(entry)
                }
            } else if isIPv6Literal(ipStr) {
                if let p = prefixStr {
                    guard let pInt = Int(p), (0...128).contains(pInt), p.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                        throw ServerCoreError.message("Address must contain IP addresses with optional /prefix")
                    }
                }
                // IPv6 dropped: tunnel is IPv4-only
            } else {
                throw ServerCoreError.message("Address must contain IP addresses with optional /prefix")
            }
        }
        guard !addresses.isEmpty else {
            throw ServerCoreError.message("Address must contain at least one IPv4 address")
        }
        guard addresses.count <= 8 else {
            throw ServerCoreError.message("Address supports at most 8 IPv4 addresses")
        }

        // DNS (unicast IPv4 only, up to 4; default 1.1.1.1)
        var dns: [String] = []
        var seenDNS = Set<String>()
        for item in list(interface, "dns") {
            if let v4 = parseIPv4HostOrder(item), v4 != 0 {
                let formatted = formatIPv4(v4)
                if seenDNS.insert(formatted).inserted {
                    dns.append(formatted)
                }
            }
        }
        if dns.count > 4 { dns = Array(dns.prefix(4)) }
        if dns.isEmpty { dns = [VPNGuardConstants.managedDNSServer] }

        // MTU
        var mtu = defaultMTU
        let mtuRaw = single(interface, "mtu")
        if !mtuRaw.isEmpty {
            mtu = try parseUint("MTU", mtuRaw, max: 1500)
            guard mtu >= 576 else {
                throw ServerCoreError.message("MTU must be in 576..1500")
            }
        }

        // Obfuscation
        var obfuscation: [String: JSONValue] = [:]
        var jminVal = 0
        var jmaxVal = 0
        for spec in uintKeys {
            let raw = single(interface, spec.iniKey)
            let val = raw.isEmpty ? 0 : try parseUint(spec.label, raw, max: spec.max)
            obfuscation[spec.field] = .int(Int64(val))
            if spec.field == "jmin" { jminVal = val }
            if spec.field == "jmax" { jmaxVal = val }
        }
        guard jminVal <= jmaxVal else {
            throw ServerCoreError.message("Jmin must not exceed Jmax")
        }
        for spec in rangeKeys {
            let raw = single(interface, spec.iniKey)
            let val = raw.isEmpty ? "" : try parseRange(spec.label, raw)
            obfuscation[spec.field] = .string(val)
        }
        for spec in chainKeys {
            let raw = single(interface, spec.iniKey)
            let val = raw.isEmpty ? "" : try parseChain(spec.label, raw)
            obfuscation[spec.field] = .string(val)
        }
        for spec in boolKeys {
            let raw = single(interface, spec.iniKey)
            let val = raw.isEmpty ? false : try parseBool(spec.label, raw)
            obfuscation[spec.field] = .bool(val)
        }
        let hpk = try parseKey("HeaderProtectionKey", single(interface, "headerprotectionkey"), optional: true)
        obfuscation["headerProtectionKey"] = .string(hpk)

        // AllowedIPs (IPv4 CIDR with strict=False host masking; must include 0.0.0.0/0)
        var allowed: [String] = []
        var seenAllowed = Set<String>()
        for item in list(peer, "allowedips") {
            let (ipStr, prefixStr): (String, String?)
            if let slashIdx = item.firstIndex(of: "/") {
                ipStr = String(item[..<slashIdx])
                prefixStr = String(item[item.index(after: slashIdx)...])
            } else {
                ipStr = item
                prefixStr = nil
            }
            if let v4 = parseIPv4HostOrder(ipStr) {
                let prefixLen: Int
                if let p = prefixStr {
                    guard let pInt = Int(p), (0...32).contains(pInt), p.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                        throw ServerCoreError.message("AllowedIPs must contain IP prefixes")
                    }
                    prefixLen = pInt
                } else {
                    prefixLen = 32
                }
                let mask: UInt32 = prefixLen == 0 ? 0 : (0xFFFF_FFFF << UInt32(32 - prefixLen))
                let network = v4 & mask
                let cidr = "\(formatIPv4(network))/\(prefixLen)"
                if seenAllowed.insert(cidr).inserted {
                    allowed.append(cidr)
                }
            } else if isIPv6Literal(ipStr) {
                if let p = prefixStr {
                    guard let pInt = Int(p), (0...128).contains(pInt), p.allSatisfy({ $0.isASCII && $0.isNumber }) else {
                        throw ServerCoreError.message("AllowedIPs must contain IP prefixes")
                    }
                }
                // IPv6 dropped
            } else {
                throw ServerCoreError.message("AllowedIPs must contain IP prefixes")
            }
        }
        guard allowed.contains("0.0.0.0/0") else {
            throw ServerCoreError.message("AllowedIPs must include 0.0.0.0/0 (a partial tunnel breaks fail-closed routing)")
        }
        guard allowed.count <= 64 else {
            throw ServerCoreError.message("AllowedIPs supports at most 64 IPv4 prefixes")
        }

        let endpointVal = single(peer, "endpoint")
        guard !endpointVal.isEmpty else {
            throw ServerCoreError.message("Endpoint is required")
        }
        let (host, port) = try parseEndpoint(endpointVal)

        let privateKey = try parseKey("PrivateKey", single(interface, "privatekey"))
        let publicKey = try parseKey("PublicKey", single(peer, "publickey"))
        let presharedKey = try parseKey("PresharedKey", single(peer, "presharedkey"), optional: true)
        let keepalive = try parseKeepalive(single(peer, "persistentkeepalive"))

        return [
            "version": .int(Int64(configVersion)),
            "interface": .object([
                "privateKey": .string(privateKey),
                "addresses": .array(addresses.map(JSONValue.string)),
                "mtu": .int(Int64(mtu)),
                "dns": .array(dns.map(JSONValue.string)),
            ]),
            "peer": .object([
                "publicKey": .string(publicKey),
                "presharedKey": .string(presharedKey),
                "endpoint": .string("\(host):\(port)"),
                "allowedIPs": .array(allowed.map(JSONValue.string)),
                "persistentKeepalive": .string(keepalive),
            ]),
            "obfuscation": .object(obfuscation),
        ]
    }

    /// Renders a clean WireGuard/AmneziaWG `.conf` from stored `awgConfig` without any PostUp/PreUp hooks.
    public static func renderConf(_ awgConfig: [String: JSONValue]) throws -> String {
        guard let iface = awgConfig["interface"]?.objectValue,
              let peer = awgConfig["peer"]?.objectValue,
              let privateKey = iface["privateKey"]?.stringValue, !privateKey.isEmpty,
              let publicKey = peer["publicKey"]?.stringValue, !publicKey.isEmpty,
              let endpoint = peer["endpoint"]?.stringValue, !endpoint.isEmpty else {
            throw ServerCoreError.message("awgConfig is incomplete and cannot be exported")
        }

        var lines: [String] = ["[Interface]"]
        lines.append("PrivateKey = \(privateKey)")
        let addresses = (iface["addresses"]?.arrayValue ?? []).compactMap(\.stringValue)
        if !addresses.isEmpty {
            lines.append("Address = \(addresses.joined(separator: ", "))")
        }
        let dns = (iface["dns"]?.arrayValue ?? []).compactMap(\.stringValue)
        if !dns.isEmpty {
            lines.append("DNS = \(dns.joined(separator: ", "))")
        }
        if let mtu = iface["mtu"]?.intValue, mtu > 0 {
            lines.append("MTU = \(mtu)")
        }
        if let obf = awgConfig["obfuscation"]?.objectValue {
            let obfKeys = [
                ("jc", "Jc"), ("jmin", "Jmin"), ("jmax", "Jmax"),
                ("s1", "S1"), ("s2", "S2"), ("s3", "S3"), ("s4", "S4"),
                ("h1", "H1"), ("h2", "H2"), ("h3", "H3"), ("h4", "H4"),
                ("i1", "I1"), ("i2", "I2"), ("i3", "I3"), ("i4", "I4"), ("i5", "I5"),
            ]
            for (jsonKey, iniKey) in obfKeys {
                guard let val = obf[jsonKey] else { continue }
                switch val {
                case .int(let i):
                    lines.append("\(iniKey) = \(i)")
                case .string(let s) where !s.isEmpty:
                    lines.append("\(iniKey) = \(s)")
                default:
                    break
                }
            }
        }

        lines.append("")
        lines.append("[Peer]")
        lines.append("PublicKey = \(publicKey)")
        if let psk = peer["presharedKey"]?.stringValue, !psk.isEmpty {
            lines.append("PresharedKey = \(psk)")
        }
        let allowed = (peer["allowedIPs"]?.arrayValue ?? []).compactMap(\.stringValue)
        if !allowed.isEmpty {
            lines.append("AllowedIPs = \(allowed.joined(separator: ", "))")
        } else {
            lines.append("AllowedIPs = 0.0.0.0/0")
        }
        lines.append("Endpoint = \(endpoint)")
        if let ka = peer["persistentKeepalive"]?.stringValue, !ka.isEmpty, ka != "0" {
            lines.append("PersistentKeepalive = \(ka)")
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func endpoint(of awgConfig: [String: JSONValue]) throws -> (host: String, port: Int) {
        guard let peer = awgConfig["peer"]?.objectValue else {
            throw ServerCoreError.message("awgConfig has no peer section")
        }
        return try parseEndpoint(peer["endpoint"]?.stringValue ?? "")
    }

    /// Build `awg.json` for `vpnguard-awg`: endpoint pinned to a literal IPv4, listeners forced to loopback.
    public static func buildDaemonConfig(
        awgConfig: [String: JSONValue],
        endpointIP: String,
        paths: VPNGuardPaths = .system
    ) throws -> [String: JSONValue] {
        guard let v4 = parseIPv4HostOrder(endpointIP) else {
            throw ServerCoreError.message("Endpoint IP must be an IPv4 address")
        }
        let formattedIP = formatIPv4(v4)
        let (_, port) = try endpoint(of: awgConfig)

        guard let iface = awgConfig["interface"],
              var peer = awgConfig["peer"]?.objectValue else {
            throw ServerCoreError.message("awgConfig has missing interface or peer section")
        }
        peer["endpoint"] = .string("\(formattedIP):\(port)")
        let obf = awgConfig["obfuscation"] ?? .object([:])

        return [
            "version": .int(Int64(configVersion)),
            "interface": iface,
            "peer": .object(peer),
            "obfuscation": obf,
            "listen": .object([
                "socks": .string(listenSocks),
                "http": .string(listenHttp),
            ]),
            "statusPath": .string(paths.awgStatusPath),
        ]
    }

    public static func daemonConfigEndpointIP(_ daemonConfig: [String: JSONValue]) -> String? {
        guard let peer = daemonConfig["peer"]?.objectValue,
              let ep = peer["endpoint"]?.stringValue,
              let (host, _) = try? parseEndpoint(ep),
              parseIPv4HostOrder(host) != nil else {
            return nil
        }
        return host
    }

    public static func validateDaemonConfig(
        _ daemonConfig: [String: JSONValue],
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> (ok: Bool, message: String) {
        let binary: String
        if FileManager.default.isExecutableFile(atPath: paths.awgBin) {
            binary = paths.awgBin
        } else {
            return (false, "vpnguard-awg is not installed (reinstall or update VPNGuard)")
        }

        guard let encoded = try? JSONValue.object(daemonConfig).encodeData(pretty: true, sortedKeys: false) else {
            return (false, "Failed encoding awgConfig for validation")
        }
        let handle: PrivateValidationDir.Handle
        do {
            handle = try PrivateValidationDir.create(prefix: "awg_val_", data: encoded, paths: paths)
        } catch {
            return (false, "vpnguard-awg check could not run: \(error)")
        }
        defer { handle.cleanup() }

        let res = runner.run(binary, ["check", "-c", handle.filePath], timeout: 10.0)
        if res.succeeded {
            return (true, "")
        }
        if res.timedOut {
            return (false, "vpnguard-awg check timed out")
        }
        let stderr = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let stdout = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = stderr.isEmpty ? (stdout.isEmpty ? "exit status \(res.status)" : stdout) : stderr
        let lastLine = raw.split(whereSeparator: \.isNewline).last.map(String.init) ?? "validation failed"
        return (false, lastLine)
    }

    public static func isPlainWireGuard(_ awgConfig: [String: JSONValue]) -> Bool {
        guard let obf = awgConfig["obfuscation"]?.objectValue else { return true }
        for val in obf.values {
            switch val {
            case .bool(let b): if b { return false }
            case .int(let i): if i != 0 { return false }
            case .double(let d): if d != 0 { return false }
            case .string(let s): if !s.isEmpty { return false }
            case .array(let a): if !a.isEmpty { return false }
            case .object(let o): if !o.isEmpty { return false }
            case .null: break
            }
        }
        return true
    }

    public static func profileFields(for awgConfig: [String: JSONValue]) throws -> [String: JSONValue] {
        let (host, port) = try endpoint(of: awgConfig)
        return [
            "protocol": .string(isPlainWireGuard(awgConfig) ? ServerProfile.wireGuardProtocol : ServerProfile.amneziaWGProtocol),
            "host": .string(host),
            "port": .int(Int64(port)),
            "transport": .string("udp"),
            "security": .string("awg"),
            "sni": .string(""),
            "flow": .string(""),
            "allowInsecure": .bool(false),
            "rawUri": .string(""),
        ]
    }
}
