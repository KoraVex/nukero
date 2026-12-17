import BypassProbeCore
import Foundation
import NukeroSchema

/// Parsed subscription body + metadata headers (ADR 0005).
public struct ParsedSubscription: Equatable, Sendable {
    public let name: String
    public let updateIntervalHours: Int
    public let userInfo: SubscriptionUserInfo?
    public let links: [String]
    /// Pre-parsed Xray JSON configs when the subscription body is an Xray JSON array or outbounds object.
    public let jsonConfigs: [[String: JSONValue]]
    public let announce: String?
    public let webPageUrl: String?
    public let supportUrl: String?
    /// Provider-announced address changes (Happ convention: `new-url`, `new-domain`, `fallback-url`
    /// as headers or `#key: value` body lines). Only proposals: `SubscriptionCommands` stores them
    /// as pending and nothing changes before the owner confirms.
    public let newURL: String?
    public let newDomain: String?
    public let fallbackURL: String?

    public init(
        name: String,
        updateIntervalHours: Int,
        userInfo: SubscriptionUserInfo?,
        links: [String],
        jsonConfigs: [[String: JSONValue]] = [],
        announce: String? = nil,
        webPageUrl: String? = nil,
        supportUrl: String? = nil,
        newURL: String? = nil,
        newDomain: String? = nil,
        fallbackURL: String? = nil
    ) {
        self.name = name
        self.updateIntervalHours = updateIntervalHours
        self.userInfo = userInfo
        self.links = links
        self.jsonConfigs = jsonConfigs
        self.announce = announce
        self.webPageUrl = webPageUrl
        self.supportUrl = supportUrl
        self.newURL = newURL
        self.newDomain = newDomain
        self.fallbackURL = fallbackURL
    }
}

/// Parses subscription payloads (base64 or plain-text share link lists) and standard
/// panel response headers (`Subscription-Userinfo`, `Profile-Update-Interval`, `Profile-Title`,
/// `Content-Disposition`). Rejects unsupported formats (HTML, Clash YAML, sing-box JSON)
/// and empty responses.
public enum SubscriptionParser {
    public static let maxServersPerSubscription = 200
    public static let maxSubscriptions = 20
    public static let defaultUpdateIntervalHours = 24
    public static let minUpdateIntervalHours = 1
    public static let maxUpdateIntervalHours = 720

    private static let supportedSchemes: [String] = [
        "vless://",
        "trojan://",
        "vmess://",
        "ss://",
        "socks://",
        "socks5://",
        "hysteria2://",
        "hy2://",
        "vpn://",
    ]

    public static func parse(
        body: String,
        headers: [String: String],
        fallbackName: String
    ) throws -> ParsedSubscription {
        let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ServerCoreError.message("Subscription response is empty")
        }

        // Detect obvious non-link formats before trying base64.
        let lowerPrefix = trimmed.prefix(256).lowercased()
        if lowerPrefix.hasPrefix("<!doctype") || lowerPrefix.hasPrefix("<html") || lowerPrefix.contains("<html") {
            throw ServerCoreError.message("Subscription returned an HTML page instead of a server list")
        }
        if lowerPrefix.contains("\nproxies:") || lowerPrefix.hasPrefix("proxies:") || lowerPrefix.contains("\nproxy-groups:") {
            throw ServerCoreError.message("Unsupported subscription format (Clash YAML is not supported yet)")
        }

        var links: [String] = []
        var jsonConfigs: [[String: JSONValue]] = []
        var bodyDirectives: [String: String] = [:]

        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            jsonConfigs = try parseXrayJSONSubscription(trimmed)
        } else {
            let decodedText: String
            if containsSupportedLinkLine(trimmed) {
                decodedText = trimmed
            } else if let b64 = decodeBase64Flexible(trimmed), !b64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let b64Trimmed = b64.trimmingCharacters(in: .whitespacesAndNewlines)
                let b64Lower = b64Trimmed.prefix(256).lowercased()
                if b64Lower.contains("proxies:") || b64Lower.hasPrefix("<!doctype") || b64Lower.hasPrefix("<html") {
                    throw ServerCoreError.message("Unsupported subscription format")
                }
                if b64Trimmed.hasPrefix("{") || b64Trimmed.hasPrefix("[") {
                    jsonConfigs = try parseXrayJSONSubscription(b64Trimmed)
                    decodedText = ""
                } else {
                    decodedText = b64
                }
            } else {
                throw ServerCoreError.message("Unsupported subscription format: expected base64, plain-text share links, or Xray JSON")
            }

            if !decodedText.isEmpty {
                for rawLine in decodedText.split(whereSeparator: \.isNewline) {
                    let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                    if line.hasPrefix("#") {
                        if let (key, value) = parseBodyDirective(line), bodyDirectives[key] == nil {
                            bodyDirectives[key] = value
                        }
                        continue
                    }
                    guard !line.isEmpty else { continue }
                    let lower = line.lowercased()
                    if supportedSchemes.contains(where: { lower.hasPrefix($0) }) {
                        links.append(line)
                        if links.count > maxServersPerSubscription {
                            throw ServerCoreError.message("Subscription contains more than \(maxServersPerSubscription) servers")
                        }
                    }
                }
            }
        }

        guard !links.isEmpty || !jsonConfigs.isEmpty else {
            throw ServerCoreError.message("Subscription contains no supported servers (vless, trojan, vmess, ss, socks, vpn, Xray JSON)")
        }

        let lowerHeaders = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        let userInfo = parseUserInfo(lowerHeaders["subscription-userinfo"])
        let interval = parseUpdateInterval(lowerHeaders["profile-update-interval"])
        let headerTitle = parseProfileTitle(lowerHeaders["profile-title"])
            ?? parseContentDispositionFilename(lowerHeaders["content-disposition"])
        let announce = parseAnnounce(lowerHeaders["announce"])
        let webPageUrl = parseSafeHTTPSURL(lowerHeaders["profile-web-page-url"])
        let supportUrl = parseSafeHTTPSURL(lowerHeaders["support-url"])
        // A header wins over the same directive in the body.
        let newURL = parseSafeHTTPSURL(lowerHeaders["new-url"] ?? bodyDirectives["new-url"])
        let newDomain = parseDomain(lowerHeaders["new-domain"] ?? bodyDirectives["new-domain"])
        let fallbackURL = parseSafeHTTPSURL(lowerHeaders["fallback-url"] ?? bodyDirectives["fallback-url"])
        let resolvedName = (headerTitle?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap {
            $0.isEmpty ? nil : $0
        } ?? fallbackName

        let safeName = (try? ServerImport.normalizeServerName(resolvedName))
            ?? (try? ServerImport.normalizeServerName(fallbackName))
            ?? "Subscription"

        return ParsedSubscription(
            name: safeName,
            updateIntervalHours: interval,
            userInfo: userInfo,
            links: links,
            jsonConfigs: jsonConfigs,
            announce: announce,
            webPageUrl: webPageUrl,
            supportUrl: supportUrl,
            newURL: newURL,
            newDomain: newDomain,
            fallbackURL: fallbackURL
        )
    }

    /// Body directives the parser understands: `#new-url: …`, `#new-domain: …`, `#fallback-url: …`.
    static let bodyDirectiveKeys: Set<String> = ["new-url", "new-domain", "fallback-url"]

    static func parseBodyDirective(_ line: String) -> (String, String)? {
        let content = line.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
        guard let colon = content.firstIndex(of: ":") else { return nil }
        let key = content[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
        guard bodyDirectiveKeys.contains(key) else { return nil }
        let value = content[content.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        return value.isEmpty ? nil : (key, value)
    }

    /// `new-domain`: a bare ASCII hostname (optionally `host:port`), no scheme, path or userinfo.
    public static func parseDomain(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !value.isEmpty, value.count <= 260,
              value.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == ":") }),
              let probe = URL(string: "https://\(value)/"), probe.host != nil,
              (try? SubscriptionSSRF.validateURL(probe.absoluteString)) != nil else {
            return nil
        }
        return value
    }

    /// The subscription URL with its host (and port) replaced by `domain`; path, query and
    /// fragment are kept. Nil when the result would not pass the SSRF URL check.
    public static func url(_ current: String, withDomain domain: String) -> String? {
        guard var comps = URLComponents(string: current) else { return nil }
        let parts = domain.split(separator: ":", maxSplits: 1)
        comps.host = String(parts[0])
        comps.port = parts.count == 2 ? Int(parts[1]) : nil
        if parts.count == 2 && comps.port == nil { return nil }
        guard let result = comps.string, (try? SubscriptionSSRF.validateURL(result)) != nil else { return nil }
        return result
    }

    /// Parses an Xray JSON subscription: either a JSON array of full Xray configs `[ {...}, ... ]`
    /// or a JSON object `{"outbounds": [ ... ]}` containing Xray proxy outbounds.
    /// Rejects sing-box JSON (outbounds with `"type"` instead of `"protocol"`) and empty lists.
    public static func parseXrayJSONSubscription(_ raw: String) throws -> [[String: JSONValue]] {
        guard let parsed = try? JSONValue.parse(string: raw) else {
            throw ServerCoreError.message("Subscription returned invalid JSON")
        }
        let supportedProtos: Set<String> = ["vless", "vmess", "trojan", "shadowsocks", "socks", "http", "hysteria"]
        var configs: [[String: JSONValue]] = []

        if let arr = parsed.arrayValue {
            for item in arr {
                guard let obj = item.objectValue else { continue }
                configs.append(obj)
                if configs.count > maxServersPerSubscription {
                    throw ServerCoreError.message("Subscription contains more than \(maxServersPerSubscription) servers")
                }
            }
            guard !configs.isEmpty else {
                throw ServerCoreError.message("JSON subscription array contains no servers")
            }
            return configs
        }

        if let obj = parsed.objectValue, let outbounds = obj["outbounds"]?.arrayValue {
            let remarksBase = obj["remarks"]?.stringValue ?? obj["name"]?.stringValue ?? ""
            var sawSingBoxOutbound = false
            for item in outbounds {
                guard let out = item.objectValue else { continue }
                if out["type"]?.stringValue != nil && out["protocol"] == nil {
                    sawSingBoxOutbound = true
                    continue
                }
                let proto = (out["protocol"]?.stringValue ?? "").lowercased()
                let tag = (out["tag"]?.stringValue ?? "").lowercased()
                if proto == "freedom" || proto == "direct" || proto == "blackhole" || tag == "direct" || tag == "block" {
                    continue
                }
                if supportedProtos.contains(proto) {
                    var single: [String: JSONValue] = ["outbounds": .array([.object(out)])]
                    let label = (out["tag"]?.stringValue).flatMap { $0.isEmpty || $0 == "proxy" ? nil : $0 } ?? remarksBase
                    if !label.isEmpty {
                        single["remarks"] = .string(label)
                    }
                    configs.append(single)
                    if configs.count > maxServersPerSubscription {
                        throw ServerCoreError.message("Subscription contains more than \(maxServersPerSubscription) servers")
                    }
                }
            }
            if configs.isEmpty {
                if sawSingBoxOutbound {
                    throw ServerCoreError.message("Unsupported subscription format (sing-box JSON is not supported)")
                }
                throw ServerCoreError.message("Unsupported subscription format (Xray JSON contains no valid proxy outbounds)")
            }
            return configs
        }

        throw ServerCoreError.message("Unsupported subscription format (expected Xray JSON array or outbounds object)")
    }

    public static func parseAnnounce(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let decoded: String
        if trimmed.lowercased().hasPrefix("base64:") {
            let encoded = String(trimmed.dropFirst("base64:".count))
            guard let text = decodeBase64Flexible(encoded) else { return nil }
            decoded = text
        } else {
            decoded = trimmed.removingPercentEncoding ?? trimmed
        }
        // Strip control chars and Unicode bidi overrides/isolates; cap at 500 chars.
        let cleanedScalars = decoded.unicodeScalars.filter { scalar in
            let v = scalar.value
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) || v == 0x200E || v == 0x200F || v == 0x061C {
                return false
            }
            let cat = scalar.properties.generalCategory
            if cat == .control && scalar != "\n" && scalar != "\t" {
                return false
            }
            return true
        }
        let cleaned = String(String.UnicodeScalarView(cleanedScalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return nil }
        return cleaned.count > 500 ? String(cleaned.prefix(500)) : cleaned
    }

    public static func parseSafeHTTPSURL(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !trimmed.contains(where: \.isWhitespace),
              let url = try? SubscriptionSSRF.validateURL(trimmed) else {
            return nil
        }
        return url.absoluteString
    }

    public static func parseUserInfo(_ raw: String?) -> SubscriptionUserInfo? {
        guard let raw, !raw.isEmpty else { return nil }
        var upload: Int64? = nil
        var download: Int64? = nil
        var total: Int64? = nil
        var expire: Int64? = nil

        for part in raw.split(separator: ";") {
            let pair = part.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespaces).lowercased()
            let valStr = pair[1].trimmingCharacters(in: .whitespaces)
            guard let val = Int64(valStr) else { continue }
            switch key {
            case "upload": upload = val
            case "download": download = val
            case "total": total = val
            case "expire": expire = val
            default: break
            }
        }
        if upload == nil && download == nil && total == nil && expire == nil {
            return nil
        }
        return SubscriptionUserInfo(upload: upload, download: download, total: total, expire: expire)
    }

    public static func parseUpdateInterval(_ raw: String?) -> Int {
        guard let raw, let parsed = Int(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            return defaultUpdateIntervalHours
        }
        return min(maxUpdateIntervalHours, max(minUpdateIntervalHours, parsed))
    }

    public static func parseProfileTitle(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.lowercased().hasPrefix("base64:") {
            let encoded = String(trimmed.dropFirst("base64:".count))
            return decodeBase64Flexible(encoded)?.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed.removingPercentEncoding ?? trimmed
    }

    public static func parseContentDispositionFilename(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        for part in raw.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespaces)
            if trimmed.lowercased().hasPrefix("filename*=") {
                var val = String(trimmed.dropFirst("filename*=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if let quoteRange = val.range(of: "''") {
                    val = String(val[quoteRange.upperBound...])
                }
                if let decoded = val.removingPercentEncoding, !decoded.isEmpty {
                    return decoded
                }
            } else if trimmed.lowercased().hasPrefix("filename=") {
                let val = String(trimmed.dropFirst("filename=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\"' "))
                if !val.isEmpty {
                    return val.removingPercentEncoding ?? val
                }
            }
        }
        return nil
    }

    /// Stable fingerprint for matching servers across subscription refreshes:
    /// `protocol | host | port | credential` (UUID / password / Reality pbk / WG peer publicKey).
    public static func serverFingerprint(_ profile: [String: JSONValue]) -> String {
        let proto = (profile["protocol"]?.stringValue ?? "vless").lowercased()
        let host = (profile["host"]?.stringValue ?? "").lowercased()
        let port = profile["port"]?.intValue ?? 0
        let credential = extractCredential(from: profile)
        return "\(proto)|\(host)|\(port)|\(credential)"
    }

    private static func extractCredential(from profile: [String: JSONValue]) -> String {
        if let awg = profile["awgConfig"]?.objectValue {
            return awg["peerPublicKey"]?.stringValue ?? awg["publicKey"]?.stringValue ?? ""
        }
        guard let xray = profile["xrayConfig"]?.objectValue,
              let outbounds = xray["outbounds"]?.arrayValue,
              let first = outbounds.first?.objectValue else {
            return ""
        }
        let settings = first["settings"]?.objectValue
        if let vnext = settings?["vnext"]?.arrayValue?.first?.objectValue,
           let user = vnext["users"]?.arrayValue?.first?.objectValue,
           let id = user["id"]?.stringValue {
            let pbk = first["streamSettings"]?["realitySettings"]?["publicKey"]?.stringValue ?? ""
            return pbk.isEmpty ? id : "\(id)|\(pbk)"
        }
        if let srv = settings?["servers"]?.arrayValue?.first?.objectValue {
            if let pwd = srv["password"]?.stringValue {
                return pwd
            }
            if let user = srv["users"]?.arrayValue?.first?.objectValue {
                let u = user["user"]?.stringValue ?? ""
                let p = user["pass"]?.stringValue ?? ""
                if !u.isEmpty || !p.isEmpty {
                    return "\(u):\(p)"
                }
            }
        }
        if let hyAuth = first["streamSettings"]?["hysteriaSettings"]?["auth"]?.stringValue, !hyAuth.isEmpty {
            return hyAuth
        }
        return ""
    }

    private static func containsSupportedLinkLine(_ text: String) -> Bool {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if supportedSchemes.contains(where: { line.hasPrefix($0) }) {
                return true
            }
        }
        return false
    }

    public static func decodeBase64Flexible(_ raw: String) -> String? {
        var cleaned = raw
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: " ", with: "")
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard !cleaned.isEmpty else { return nil }
        let rem = cleaned.count % 4
        if rem == 1 { return nil }
        if rem > 0 {
            cleaned.append(String(repeating: "=", count: 4 - rem))
        }
        guard let data = Data(base64Encoded: cleaned) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
