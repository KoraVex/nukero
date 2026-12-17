import Foundation

/// Single redaction engine shared across CLI logs, crash output, and `nukero-netwatch`.
public enum SecretRedactor {
    private static let uriRegex = try? NSRegularExpression(
        pattern: #"\b(vless|trojan|ss|vmess|vpn|socks|socks5|hysteria2|hy2)://[^\s"'<>]+"#,
        options: [.caseInsensitive]
    )
    private static let httpCredsURIRegex = try? NSRegularExpression(
        pattern: #"\b(https?://)[^/\s"'<>@]+@[^\s"'<>]+"#,
        options: [.caseInsensitive]
    )
    private static let uuidRegex = try? NSRegularExpression(
        pattern: #"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"#,
        options: []
    )
    private static let iniKeyRegex = try? NSRegularExpression(
        pattern: #"^(\s*(?:PrivateKey|PresharedKey|PublicKey|HeaderProtectionKey|I[1-5])\s*=\s*)\S.*$"#,
        options: [.caseInsensitive, .anchorsMatchLines]
    )
    private static let uapiKeyRegex = try? NSRegularExpression(
        pattern: #"\b((?:private_key|preshared_key|public_key|header_protection_key)=)[0-9A-Za-z+/=]+"#,
        options: [.caseInsensitive]
    )
    private static let bearerRegex = try? NSRegularExpression(
        pattern: #"(Bearer\s+)[A-Za-z0-9._\-]+"#,
        options: [.caseInsensitive]
    )
    private static let hwidHeaderRegex = try? NSRegularExpression(
        pattern: #"(x-hwid\s*[:=]\s*)[A-Za-z0-9._\-]+"#,
        options: [.caseInsensitive]
    )
    private static let queryParamRegex = try? NSRegularExpression(
        pattern: #"([?&](?:pbk|publicKey|sid|shortId|password|obfs-password|psk|secret|token|auth|sub)=)[^&\s#]+"#,
        options: [.caseInsensitive]
    )
    private static let queryEncryptionRegex = try? NSRegularExpression(
        pattern: #"([?&]encryption=)(?!none(?:&|#|\s|$))[^&\s#]+"#,
        options: [.caseInsensitive]
    )
    private static let subscriptionURLRegex = try? NSRegularExpression(
        pattern: #"(https?://[^/\s"'<>]+/(?:(?:api/[^/\s"'<>]+/)*(?:sub|subscribe|subscription|client/subscribe))(?:/|\?)?)[^\s"'<>]+"#,
        options: [.caseInsensitive]
    )
    private static let jsonFieldRegex = try? NSRegularExpression(
        pattern: #"("(?:publicKey|shortId|secret|id|password|pass|psk|privateKey|presharedKey|headerProtectionKey|i[1-5]|token|auth|subscriptionUrl|pendingUrl|declinedUrl|fallbackUrl|pendingFallbackUrl|declinedFallbackUrl)"\s*:\s*")[^"]+(")"#,
        options: [.caseInsensitive]
    )
    private static let jsonEncryptionRegex = try? NSRegularExpression(
        pattern: #"("encryption"\s*:\s*")(?!none")[^"]+(")"#,
        options: [.caseInsensitive]
    )

    /// Redacts share links, UUIDs, Reality/AmneziaWG keys, Bearer tokens, query/JSON secrets,
    /// and any caller-supplied literal secrets (hosts, IPs, SNI, API secret).
    public static func redact(_ text: String, extraSecrets: [String] = []) -> String {
        guard !text.isEmpty else { return text }

        var out = text

        if let uriRegex {
            let ns = out as NSString
            let matches = uriRegex.matches(in: out, range: NSRange(location: 0, length: ns.length))
            if !matches.isEmpty {
                var result = out
                for match in matches.reversed() {
                    guard match.numberOfRanges >= 2,
                          let fullRange = Range(match.range, in: result),
                          let schemeRange = Range(match.range(at: 1), in: result) else {
                        continue
                    }
                    let scheme = result[schemeRange].lowercased()
                    result.replaceSubrange(fullRange, with: "\(scheme)://[REDACTED]")
                }
                out = result
            }
        }

        out = replace(out, regex: httpCredsURIRegex, template: "$1[REDACTED]")
        out = replace(out, regex: uuidRegex, template: "[REDACTED_UUID]")
        out = replace(out, regex: iniKeyRegex, template: "$1[REDACTED]")
        out = replace(out, regex: uapiKeyRegex, template: "$1[REDACTED]")
        out = replace(out, regex: bearerRegex, template: "$1[REDACTED_SECRET]")
        out = replace(out, regex: hwidHeaderRegex, template: "$1[REDACTED_HWID]")
        out = replace(out, regex: subscriptionURLRegex, template: "$1[REDACTED_SUB]")
        out = replace(out, regex: queryParamRegex, template: "$1[REDACTED]")
        out = replace(out, regex: queryEncryptionRegex, template: "$1[REDACTED]")
        out = replace(out, regex: jsonFieldRegex, template: "$1[REDACTED]$2")
        out = replace(out, regex: jsonEncryptionRegex, template: "$1[REDACTED]$2")

        if !extraSecrets.isEmpty {
            let sorted = extraSecrets.filter { !$0.isEmpty }.sorted { $0.count > $1.count }
            for lit in sorted {
                out = out.replacingOccurrences(of: lit, with: "[REDACTED_SERVER]")
            }
        }

        return out
    }

    private static func replace(_ input: String, regex: NSRegularExpression?, template: String) -> String {
        guard let regex else { return input }
        let range = NSRange(location: 0, length: (input as NSString).length)
        return regex.stringByReplacingMatches(in: input, options: [], range: range, withTemplate: template)
    }
}
