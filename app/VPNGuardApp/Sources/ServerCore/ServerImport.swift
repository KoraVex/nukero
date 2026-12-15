import BypassProbeCore
import Darwin
import Foundation
import StateCore
import VPNGuardSchema

/// Unified server format detection, parsing, display name validation, and public view projection.
public enum ServerImport {
    public static let formatVless = "vless"
    public static let formatTrojan = "trojan"
    public static let formatVmess = "vmess"
    public static let formatShadowsocks = "shadowsocks"
    public static let formatSocks = "socks"
    public static let formatHTTP = "http"
    public static let formatHysteria2 = "hysteria2"
    public static let formatXrayJSON = "xray-json"
    public static let formatAWGConf = "awg-conf"
    public static let formatAmneziaKey = "amnezia-key"

    /// Counted in Unicode code points (scalars), matching Python `len(str)` and `VPNGuardApp`.
    public static let serverNameMaxChars = 64

    /// TEST-NET-1 (RFC 5737) placeholder used during syntax-only `vpnguard-awg check`.
    private static let validationPlaceholderIP = "192.0.2.1"

    public struct ParseResult {
        public let profile: [String: JSONValue]
        public let detectedFormat: String
        public let container: String?
        public let skippedContainers: [String]
    }

    public static func detectFormat(_ text: String) -> String? {
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = String(stripped.prefix(16)).lowercased()
        if lowered.hasPrefix("vless://") { return formatVless }
        if lowered.hasPrefix("trojan://") { return formatTrojan }
        if lowered.hasPrefix("vmess://") { return formatVmess }
        if lowered.hasPrefix("ss://") { return formatShadowsocks }
        if lowered.hasPrefix("socks5://") || lowered.hasPrefix("socks://") { return formatSocks }
        if lowered.hasPrefix("http://") { return formatHTTP }
        if lowered.hasPrefix("hysteria2://") || lowered.hasPrefix("hy2://") { return formatHysteria2 }
        if lowered.hasPrefix(AmneziaKeyDecoder.prefix) { return formatAmneziaKey }
        if stripped.hasPrefix("{") { return formatXrayJSON }
        if AWGConfig.looksLikeAWGConf(stripped) { return formatAWGConf }
        return nil
    }

    /// `happ://add/<link>` becomes the wrapped share link; other `happ://` links are not servers.
    public static func unwrapHappLink(_ text: String) throws -> String {
        switch HappLink.parse(text) {
        case nil:
            return text
        case .add(let payload)?:
            if payload.lowercased().hasPrefix("https://") {
                throw ServerCoreError.message("This happ://add link wraps a subscription URL: use 'vpnguard server sub-import --stdin'")
            }
            return payload
        case .routing?, .routingOff?:
            throw ServerCoreError.message("This is a Happ routing profile, not a server: import it in the app (Sites and domains → Rule profile)")
        case .encrypted?:
            throw ServerCoreError.message("Encrypted happ://crypt links can only be opened by Happ: ask the provider for a plain subscription URL")
        case .unsupported?:
            throw ServerCoreError.message("Unsupported happ:// link")
        }
    }

    private static func buildAWGProfile(
        awgConfig: [String: JSONValue],
        name: String,
        prober: BypassProbing?
    ) throws -> [String: JSONValue] {
        var profile = try AWGConfig.profileFields(for: awgConfig)
        let proto = profile["protocol"]?.stringValue ?? ServerProfile.amneziaWGProtocol
        let host = profile["host"]?.stringValue ?? ""
        let defaultTitle = (proto == ServerProfile.wireGuardProtocol ? "WireGuard" : "AmneziaWG") + " \(host)"
        let resolvedProber = prober ?? BypassProbeClient()
        let resolvedIPs = resolvedProber.resolveHostIPv4(host)

        profile["id"] = .string(UUID().uuidString.lowercased())
        profile["name"] = .string(name.isEmpty ? defaultTitle : name)
        profile["resolvedIps"] = .array(resolvedIPs.map(JSONValue.string))
        profile["awgConfig"] = .object(awgConfig)
        return profile
    }

    public static func parseServerText(
        _ text: String,
        name: String = "",
        prober: BypassProbing? = nil
    ) throws -> ParseResult {
        let text = try unwrapHappLink(text)
        guard let fmt = detectFormat(text) else {
            throw ServerCoreError.message(
                "Unsupported format: expected a vless://, trojan://, vmess:// or ss:// link, a vpn:// key, a WireGuard/AmneziaWG .conf ([Interface]) or an Xray JSON object"
            )
        }
        let stripped = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var profile: [String: JSONValue]
        var container: String? = nil
        var skippedContainers: [String] = []

        switch fmt {
        case formatVless:
            profile = try VlessURIParser.parse(stripped, prober: prober)
        case formatTrojan:
            profile = try TrojanURIParser.parse(stripped, prober: prober)
        case formatVmess:
            profile = try VmessURIParser.parse(stripped, prober: prober)
        case formatShadowsocks:
            profile = try ShadowsocksURIParser.parse(stripped, prober: prober)
        case formatSocks, formatHTTP:
            profile = try SocksURIParser.parse(stripped, prober: prober)
        case formatHysteria2:
            profile = try Hysteria2URIParser.parse(stripped, prober: prober)
        case formatXrayJSON:
            let parsed: JSONValue
            do {
                parsed = try JSONValue.parse(string: stripped)
            } catch {
                throw ServerCoreError.message("Invalid JSON: \(error)")
            }
            guard let obj = parsed.objectValue else {
                throw ServerCoreError.message("Server JSON must be an object")
            }
            profile = try ServerProfileBuilder.parseXrayServerJSON(obj, prober: prober)
        case formatAWGConf:
            let awgCfg = try AWGConfig.parseConf(stripped)
            profile = try buildAWGProfile(awgConfig: awgCfg, name: name, prober: prober)
        case formatAmneziaKey:
            let extracted = try AmneziaKeyDecoder.extractConfig(stripped)
            container = extracted.container
            skippedContainers = extracted.skipped
            let keyName = name.isEmpty ? extracted.name : name
            if extracted.kind == UpstreamEngineKind.amneziaWG.rawValue, let awgText = extracted.awgText {
                let awgCfg = try AWGConfig.parseConf(awgText, dnsSubstitutions: extracted.dnsSubstitutions)
                profile = try buildAWGProfile(awgConfig: awgCfg, name: keyName, prober: prober)
            } else if let xrayObj = extracted.xrayJSON {
                profile = try ServerProfileBuilder.parseXrayServerJSON(
                    xrayObj,
                    defaultName: keyName.isEmpty ? "Imported Profile" : keyName,
                    prober: prober
                )
            } else {
                throw ServerCoreError.message("vpn:// container '\(extracted.container)' carries no client config")
            }
        default:
            throw ServerCoreError.message("Unsupported format")
        }

        if !name.isEmpty && UpstreamEngineRegistry.engineForServer(.object(profile)) != .amneziaWG {
            profile["name"] = .string(name)
        }
        return ParseResult(
            profile: profile,
            detectedFormat: fmt,
            container: container,
            skippedContainers: skippedContainers
        )
    }

    public static func normalizeServerName(_ value: String) throws -> String {
        let name = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else {
            throw ServerCoreError.message("Server name is empty")
        }
        guard name.unicodeScalars.count <= serverNameMaxChars else {
            throw ServerCoreError.message("Server name is longer than \(serverNameMaxChars) characters")
        }
        for scalar in name.unicodeScalars {
            let cat = scalar.properties.generalCategory
            if cat == .control || cat == .lineSeparator || cat == .paragraphSeparator {
                throw ServerCoreError.message("Server name contains control characters or line breaks")
            }
        }
        return name
    }

    /// Split `server import` input into `(serverText, displayName)`.
    public static func splitImportRequest(_ raw: String) throws -> (text: String, name: String) {
        let stripped = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard stripped.hasPrefix("{"),
              let parsed = try? JSONValue.parse(string: stripped),
              let obj = parsed.objectValue,
              Set(obj.keys) == ["config", "name"],
              let config = obj["config"]?.stringValue else {
            return (raw, "")
        }
        guard let rawName = obj["name"]?.stringValue else {
            throw ServerCoreError.message("Server name must be a string")
        }
        let normalized = try normalizeServerName(rawName)
        return (config, normalized)
    }

    public static func nameFromConfigPath(_ path: String) -> String {
        let base = (path as NSString).lastPathComponent
        let stem = (base as NSString).deletingPathExtension
        return (try? normalizeServerName(stem)) ?? ""
    }

    public static func validationDaemonConfig(
        for profile: [String: JSONValue],
        paths: VPNGuardPaths = .system
    ) throws -> [String: JSONValue] {
        guard let awgCfg = profile["awgConfig"]?.objectValue else {
            throw ServerCoreError.message("Server profile does not contain valid awgConfig")
        }
        let (host, _) = try AWGConfig.endpoint(of: awgCfg)
        var candidates: [String] = [host]
        if let resolved = profile["resolvedIps"]?.arrayValue {
            for item in resolved {
                if let s = item.stringValue { candidates.append(s) }
            }
        }
        for candidate in candidates {
            if BypassProbeClient.isIPv4Literal(candidate) {
                return try AWGConfig.buildDaemonConfig(awgConfig: awgCfg, endpointIP: candidate, paths: paths)
            }
        }
        return try AWGConfig.buildDaemonConfig(awgConfig: awgCfg, endpointIP: validationPlaceholderIP, paths: paths)
    }

    public static func hasVlessEncryption(_ profile: [String: JSONValue]) -> Bool {
        guard (profile["protocol"]?.stringValue ?? "").lowercased() == "vless",
              let outbounds = profile["xrayConfig"]?["outbounds"]?.arrayValue else {
            return false
        }
        for item in outbounds {
            guard let out = item.objectValue,
                  (out["protocol"]?.stringValue ?? "").lowercased() == "vless",
                  let vnext = out["settings"]?["vnext"]?.arrayValue?.first?.objectValue,
                  let user = vnext["users"]?.arrayValue?.first?.objectValue,
                  let enc = user["encryption"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !enc.isEmpty, enc != "none" else {
                continue
            }
            return true
        }
        return false
    }

    public static func publicServerView(
        profile: [String: JSONValue],
        activeId: String,
        relayServerName: String? = nil
    ) -> [String: JSONValue] {
        let rawRelay = profile["relayServerId"]?.stringValue
        let relayId: JSONValue = (rawRelay?.isEmpty == false) ? .string(rawRelay ?? "") : .null
        let relayNameVal: JSONValue = relayServerName.map(JSONValue.string) ?? .null
        let id = profile["id"]?.stringValue ?? ""
        return [
            "id": .string(id),
            "name": .string(profile["name"]?.stringValue ?? "Unnamed"),
            "protocol": .string(profile["protocol"]?.stringValue ?? "vless"),
            "engine": .string(UpstreamEngineRegistry.engineForServer(.object(profile)).rawValue),
            "host": .string(profile["host"]?.stringValue ?? ""),
            "port": .int(Int64(profile["port"]?.intValue ?? 443)),
            "transport": .string(profile["transport"]?.stringValue ?? "tcp"),
            "security": .string(profile["security"]?.stringValue ?? "none"),
            "sni": .string(profile["sni"]?.stringValue ?? ""),
            "flow": .string(profile["flow"]?.stringValue ?? ""),
            TLSVerification.pinnedKey: .bool(TLSVerification.flags(of: profile).pinned),
            TLSVerification.insecureIgnoredKey: .bool(TLSVerification.flags(of: profile).insecureIgnored),
            "isActive": .bool(id == activeId),
            "relayServerId": relayId,
            "relayServerName": relayNameVal,
            "vlessEncryption": .bool(hasVlessEncryption(profile)),
        ]
    }
}
