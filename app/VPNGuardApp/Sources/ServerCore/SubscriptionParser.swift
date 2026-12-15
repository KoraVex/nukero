import BypassProbeCore
import Foundation
import VPNGuardSchema

/// Parsed subscription body + metadata headers (ADR 0005).
public struct ParsedSubscription: Equatable, Sendable {
    public let name: String
    public let updateIntervalHours: Int
    public let userInfo: SubscriptionUserInfo?
    public let links: [String]

    public init(
        name: String,
        updateIntervalHours: Int,
        userInfo: SubscriptionUserInfo?,
        links: [String]
    ) {
        self.name = name
        self.updateIntervalHours = updateIntervalHours
        self.userInfo = userInfo
        self.links = links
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
        if trimmed.hasPrefix("{") && (trimmed.contains("\"outbounds\"") || trimmed.contains("\"inbounds\"")) {
            throw ServerCoreError.message("Unsupported subscription format (sing-box/JSON is not supported yet)")
        }
        if lowerPrefix.contains("\nproxies:") || lowerPrefix.hasPrefix("proxies:") || lowerPrefix.contains("\nproxy-groups:") {
            throw ServerCoreError.message("Unsupported subscription format (Clash YAML is not supported yet)")
        }

        let decodedText: String
        if containsSupportedLinkLine(trimmed) {
            decodedText = trimmed
        } else if let b64 = decodeBase64Flexible(trimmed), !b64.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let b64Lower = b64.prefix(256).lowercased()
            if b64Lower.contains("proxies:") || b64Lower.hasPrefix("<!doctype") || b64Lower.hasPrefix("<html") {
                throw ServerCoreError.message("Unsupported subscription format")
            }
            decodedText = b64
        } else {
            throw ServerCoreError.message("Unsupported subscription format: expected base64 or plain-text list of share links")
        }

        var links: [String] = []
        for rawLine in decodedText.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let lower = line.lowercased()
            if supportedSchemes.contains(where: { lower.hasPrefix($0) }) {
                links.append(line)
                if links.count > maxServersPerSubscription {
                    throw ServerCoreError.message("Subscription contains more than \(maxServersPerSubscription) servers")
                }
            }
        }

        guard !links.isEmpty else {
            throw ServerCoreError.message("Subscription contains no supported servers (vless, trojan, vmess, ss, vpn)")
        }

        let lowerHeaders = Dictionary(uniqueKeysWithValues: headers.map { ($0.key.lowercased(), $0.value) })
        let userInfo = parseUserInfo(lowerHeaders["subscription-userinfo"])
        let interval = parseUpdateInterval(lowerHeaders["profile-update-interval"])
        let headerTitle = parseProfileTitle(lowerHeaders["profile-title"])
            ?? parseContentDispositionFilename(lowerHeaders["content-disposition"])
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
            links: links
        )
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
