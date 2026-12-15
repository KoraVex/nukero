import Foundation
import VPNGuardSchema

public enum DeepLinkPayload: Equatable, Identifiable, Sendable {
    case subscription(url: String, displayHost: String)
    case server(payload: String, format: ServerImportFormat, displayHost: String)

    public var id: String {
        switch self {
        case .subscription(let url, _): return "sub:\(url)"
        case .server(let payload, _, _): return "srv:\(payload)"
        }
    }

    public var displayHost: String {
        switch self {
        case .subscription(_, let host): return host
        case .server(_, _, let host): return host
        }
    }
}

/// Safe parser for `vpnguard://import/...` and `vpnguard://add/...` deep links.
///
/// Security invariants:
/// - Rejects any payload larger than 16 KiB.
/// - Strips Unicode bidi override/isolate controls (`U+202A–U+202E`, `U+2066–U+2069`, `U+200E`, `U+200F`, `U+061C`).
/// - Displays host in ASCII Punycode (`URLComponents.host` / IDNA) so homographs are visible.
/// - NEVER accepts `on`, `off`, `activate`, or any other control verb.
public enum DeepLinkParser {
    public static let maxBytes = 16 * 1024

    public static func stripBidi(_ text: String) -> String {
        let filtered = text.unicodeScalars.filter { scalar in
            let v = scalar.value
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v)
                || v == 0x200E || v == 0x200F || v == 0x061C {
                return false
            }
            return true
        }
        return String(String.UnicodeScalarView(filtered))
    }

    public static func parse(_ url: URL) -> DeepLinkPayload? {
        let rawStr = url.absoluteString
        guard rawStr.utf8.count <= maxBytes else { return nil }
        guard url.scheme?.lowercased() == "vpnguard" else { return nil }

        let action = (url.host ?? "").lowercased()
        guard action == "import" || action == "add" else {
            // Strictly forbid on/off/activate or any other verb
            return nil
        }

        // Extract payload from `?url=...` query param or path after `/import/` / `/add/`
        var extracted: String? = nil
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let qItem = comps.queryItems?.first(where: { $0.name.lowercased() == "url" || $0.name.lowercased() == "config" }),
           let val = qItem.value, !val.isEmpty {
            extracted = val
        } else {
            // Raw substring after `vpnguard://import/` or `vpnguard://add/` preserves query/fragment of inner URI
            let prefix = "vpnguard://\(action)/"
            if rawStr.lowercased().hasPrefix(prefix) {
                let tail = String(rawStr.dropFirst(prefix.count))
                if !tail.isEmpty {
                    extracted = tail.removingPercentEncoding ?? tail
                }
            }
        }

        guard let rawPayload = extracted else { return nil }
        let cleaned = stripBidi(rawPayload).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, cleaned.utf8.count <= maxBytes else { return nil }

        let fmt = ServerImportFormat.detect(cleaned)
        switch fmt {
        case .subscription:
            guard let target = URL(string: cleaned),
                  target.scheme?.lowercased() == "https",
                  let host = punycodeHost(from: target), !host.isEmpty else {
                return nil
            }
            return .subscription(url: cleaned, displayHost: host)
        case .vless, .trojan, .vmess, .shadowsocks, .socks, .hysteria2, .amneziaKey, .amneziaWGConf, .xrayJSON:
            let host = extractDisplayHost(from: cleaned, format: fmt)
            return .server(payload: cleaned, format: fmt, displayHost: host)
        case .httpProxy, .unknown:
            return nil
        }
    }

    private static func punycodeHost(from url: URL) -> String? {
        // `URLComponents(url:resolvingAgainstBaseURL:)` encodes IDN hosts to ASCII Punycode via `encodedHost` on macOS 13+.
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            if let encoded = comps.percentEncodedHost, !encoded.isEmpty {
                return stripBidi(encoded)
            }
            if let host = comps.host, !host.isEmpty {
                return stripBidi(host)
            }
        }
        return url.host.map(stripBidi)
    }

    private static func extractDisplayHost(from payload: String, format: ServerImportFormat) -> String {
        switch format {
        case .vless, .trojan, .socks, .httpProxy, .hysteria2:
            if let url = URL(string: payload), let h = punycodeHost(from: url), !h.isEmpty {
                return h
            }
        case .amneziaWGConf:
            if let ep = AmneziaWGConfPreview.parse(payload) {
                return stripBidi(ep.host)
            }
        case .xrayJSON:
            if case .success(let prev) = VlessPreviewParser.parseJson(jsonString: payload) {
                return stripBidi(prev.host)
            }
        default:
            break
        }
        return format.title
    }
}
