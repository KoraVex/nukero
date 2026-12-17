import Foundation
import NukeroSchema

public enum DeepLinkPayload: Equatable, Identifiable, Sendable {
    case subscription(url: String, displayHost: String)
    case server(payload: String, format: ServerImportFormat, displayHost: String)
    /// `nukero://rules?…` — a rule profile; reviewed in `RuleProfileImportSheet`, never applied on open.
    case rules(link: String)

    public var id: String {
        switch self {
        case .subscription(let url, _): return "sub:\(url)"
        case .server(let payload, _, _): return "srv:\(payload)"
        case .rules(let link): return "rules:\(link)"
        }
    }

    public var displayHost: String {
        switch self {
        case .subscription(_, let host): return host
        case .server(_, _, let host): return host
        case .rules: return ""
        }
    }
}

/// Safe parser for `nukero://import/...`, `nukero://add/...` and `nukero://rules?...` deep links.
///
/// Security invariants:
/// - Rejects any payload larger than 16 KiB.
/// - Strips Unicode bidi override/isolate controls (`U+202A–U+202E`, `U+2066–U+2069`, `U+200E`, `U+200F`, `U+061C`).
/// - Displays host in ASCII Punycode (`IDNA.asciiHostname`) so homographs are visible.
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
        guard url.scheme?.lowercased() == "nukero" else { return nil }

        let action = (url.host ?? "").lowercased()
        if action == "rules" {
            // Decoded and size-checked again by `RuleProfileShareLink.decode` in the review sheet.
            return .rules(link: stripBidi(rawStr))
        }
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
            // Raw substring after `nukero://import/` or `nukero://add/` preserves query/fragment of inner URI
            let prefix = "nukero://\(action)/"
            if rawStr.lowercased().hasPrefix(prefix) {
                let tail = String(rawStr.dropFirst(prefix.count))
                if !tail.isEmpty {
                    extracted = tail.removingPercentEncoding ?? tail
                }
            }
        }

        guard let rawPayload = extracted else { return nil }
        // `nukero://import/happ://add/<link>` from a provider page made for Happ: use the inner link.
        let cleaned = HappLink.unwrapAdd(stripBidi(rawPayload).trimmingCharacters(in: .whitespacesAndNewlines))
        guard !cleaned.isEmpty, cleaned.utf8.count <= maxBytes else { return nil }

        let fmt = ServerImportFormat.detect(cleaned)
        switch fmt {
        case .subscription:
            guard let target = URL(string: cleaned),
                  target.scheme?.lowercased() == "https",
                  let host = displayHost(fromURIString: cleaned), !host.isEmpty else {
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

    /// ASCII (Punycode) form of a URL's host for the confirmation sheet, so an IDN homograph such as
    /// `аpple.com` (Cyrillic `а`) is shown as `xn--pple-43d.com`, never as look-alike Unicode.
    /// Works on the raw string: `URLComponents.percentEncodedHost` would show `%D0%B0pple.com`.
    static func displayHost(fromURIString uri: String) -> String? {
        guard let schemeEnd = uri.range(of: "://") else { return nil }
        let rest = uri[schemeEnd.upperBound...]
        let authorityEnd = rest.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? rest.endIndex
        let authority = rest[rest.startIndex..<authorityEnd]
        let hostPort = authority.lastIndex(of: "@").map { authority[authority.index(after: $0)...] } ?? authority
        var host: Substring
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return nil }
            return stripBidi(String(hostPort[hostPort.startIndex...close])).lowercased()
        } else if let colon = hostPort.firstIndex(of: ":") {
            host = hostPort[hostPort.startIndex..<colon]
        } else {
            host = hostPort
        }
        let decoded = String(host).removingPercentEncoding ?? String(host)
        let cleaned = stripBidi(decoded).trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, let ascii = try? IDNA.asciiHostname(cleaned) else { return nil }
        // Reject anything that is still not a plain hostname after encoding.
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._")
        guard ascii.unicodeScalars.allSatisfy({ allowed.contains($0) }) else { return nil }
        return ascii.lowercased()
    }

    private static func extractDisplayHost(from payload: String, format: ServerImportFormat) -> String {
        switch format {
        case .vless, .trojan, .socks, .httpProxy, .hysteria2:
            if let h = displayHost(fromURIString: payload), !h.isEmpty {
                return h
            }
        case .amneziaWGConf:
            if let ep = AmneziaWGConfPreview.parse(payload) {
                return asciiDisplay(ep.host)
            }
        case .xrayJSON:
            if case .success(let prev) = VlessPreviewParser.parseJson(jsonString: payload) {
                return asciiDisplay(prev.host)
            }
        default:
            break
        }
        return format.title
    }

    /// Bare host (no scheme) to its ASCII display form; falls back to the bidi-stripped input.
    private static func asciiDisplay(_ host: String) -> String {
        let bracketed = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        return displayHost(fromURIString: "x://\(bracketed)") ?? stripBidi(host)
    }
}

/// Single-slot inbox for deep links delivered by `AppDelegate`.
///
/// Policy: a link is shown only if it can be shown *now*. A link that arrives while any sheet or
/// modal is on screen, or that waited longer than `maxAge` (e.g. delivered at cold launch but the
/// window opened much later), is discarded instead of popping up later out of context, where the
/// user could confirm an import they no longer associate with a click.
public struct DeepLinkInbox: Sendable {
    public static let maxAge: TimeInterval = 30

    public enum Outcome: Equatable, Sendable {
        case none
        case present(URL)
        case discardedBusy
        case discardedStale
    }

    private var pending: (url: URL, receivedAt: Date)?

    public init() {}

    public mutating func receive(_ url: URL, at date: Date = Date()) {
        pending = (url, date)
    }

    /// Always empties the inbox: a link is either presented now or dropped, never deferred.
    public mutating func take(now: Date = Date(), isBusy: Bool) -> Outcome {
        guard let item = pending else { return .none }
        pending = nil
        if now.timeIntervalSince(item.receivedAt) > Self.maxAge { return .discardedStale }
        if isBusy { return .discardedBusy }
        return .present(item.url)
    }
}
