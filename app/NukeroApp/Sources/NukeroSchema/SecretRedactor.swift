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
        pattern: #"(Bearer\s+)[A-Za-z0-9._~+/\-]+=*"#,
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
        pattern: #"("(?:publicKey|shortId|secret|id|password|pass|psk|privateKey|presharedKey|headerProtectionKey|i[1-5]|token|auth|subscriptionUrl|pendingUrl|declinedUrl|fallbackUrl|pendingFallbackUrl|declinedFallbackUrl)"\s*:\s*")(?:[^"\\]|\\.)++(")"#,
        options: [.caseInsensitive]
    )
    private static let jsonEncryptionRegex = try? NSRegularExpression(
        pattern: #"("encryption"\s*:\s*")(?!none")(?:[^"\\]|\\.)++(")"#,
        options: [.caseInsensitive]
    )

    /// Pre-compiled extra literal secrets so batch redaction (e.g. 8 logs in `nukero logs`)
    /// compiles the combined alternation regex once instead of 8 times.
    public struct CompiledSecrets: Sendable {
        fileprivate let sortedLiterals: [String]
        fileprivate let combinedRegex: NSRegularExpression?

        public init(extraSecrets: [String]) {
            let sorted = Array(Set(extraSecrets.filter { !$0.isEmpty })).sorted { $0.count > $1.count }
            self.sortedLiterals = sorted
            if sorted.count > 10 {
                let pattern = sorted.map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "|")
                self.combinedRegex = try? NSRegularExpression(pattern: pattern, options: [])
            } else {
                self.combinedRegex = nil
            }
        }
    }

    /// Redacts share links, UUIDs, Reality/AmneziaWG keys, Bearer tokens, query/JSON secrets,
    /// and any caller-supplied literal secrets (hosts, IPs, SNI, API secret).
    public static func redact(_ text: String, extraSecrets: [String] = []) -> String {
        guard !text.isEmpty else { return text }
        return redact(text, compiled: CompiledSecrets(extraSecrets: extraSecrets))
    }

    /// Redacts text using a pre-compiled `CompiledSecrets` set.
    public static func redact(_ text: String, compiled: CompiledSecrets) -> String {
        guard !text.isEmpty else { return text }

        let mutable = NSMutableString(string: text)

        if let uriRegex {
            let matches = uriRegex.matches(in: mutable as String, range: NSRange(location: 0, length: mutable.length))
            if !matches.isEmpty {
                for match in matches.reversed() {
                    guard match.numberOfRanges >= 2 else { continue }
                    let scheme = mutable.substring(with: match.range(at: 1)).lowercased()
                    mutable.replaceCharacters(in: match.range, with: "\(scheme)://[REDACTED]")
                }
            }
        }

        replaceInPlace(mutable, regex: httpCredsURIRegex, template: "$1[REDACTED]")
        replaceInPlace(mutable, regex: uuidRegex, template: "[REDACTED_UUID]")
        replaceInPlace(mutable, regex: iniKeyRegex, template: "$1[REDACTED]")
        replaceInPlace(mutable, regex: uapiKeyRegex, template: "$1[REDACTED]")
        replaceInPlace(mutable, regex: bearerRegex, template: "$1[REDACTED_SECRET]")
        replaceInPlace(mutable, regex: hwidHeaderRegex, template: "$1[REDACTED_HWID]")
        replaceInPlace(mutable, regex: subscriptionURLRegex, template: "$1[REDACTED_SUB]")
        replaceInPlace(mutable, regex: queryParamRegex, template: "$1[REDACTED]")
        replaceInPlace(mutable, regex: queryEncryptionRegex, template: "$1[REDACTED]")
        replaceInPlace(mutable, regex: jsonFieldRegex, template: "$1[REDACTED]$2")
        replaceInPlace(mutable, regex: jsonEncryptionRegex, template: "$1[REDACTED]$2")

        if !compiled.sortedLiterals.isEmpty {
            if let combined = compiled.combinedRegex {
                replaceInPlace(mutable, regex: combined, template: "[REDACTED_SERVER]")
            } else {
                for lit in compiled.sortedLiterals {
                    mutable.replaceOccurrences(of: lit, with: "[REDACTED_SERVER]", options: [], range: NSRange(location: 0, length: mutable.length))
                }
            }
        }

        return mutable as String
    }

    private static func replaceInPlace(_ mutable: NSMutableString, regex: NSRegularExpression?, template: String) {
        guard let regex else { return }
        regex.replaceMatches(in: mutable, options: [], range: NSRange(location: 0, length: mutable.length), withTemplate: template)
    }
}
