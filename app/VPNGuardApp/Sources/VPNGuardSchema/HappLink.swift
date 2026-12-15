import Foundation

/// Interoperability with share links in the public `happ://` format, so a user moving from the
/// Happ client can paste what their provider gave them. VPNGuard never registers the `happ`
/// URL scheme (it would hijack another app's links); these links are recognised only as text
/// pasted into the import field, decoded from a QR code, or passed to the CLI.
///
/// - `happ://add/<link or https URL>` (raw or percent-encoded) wraps a normal share link or
///   subscription URL and is unwrapped to it.
/// - `happ://routing/add/<base64 JSON>` and `happ://routing/onadd/<base64 JSON>` carry a routing
///   profile, converted on the app side into a rule profile the user reviews before saving.
/// - `happ://crypt…/` links are encrypted by the provider so that only Happ can read them; they
///   are reported as such and never decrypted.
public enum HappLink: Equatable, Sendable {
    case add(payload: String)
    case routing(json: String, activate: Bool)
    case routingOff
    case encrypted
    case unsupported

    public static let scheme = "happ://"
    /// Routing profiles are a few KiB; anything larger is not a profile.
    public static let maxBytes = 256 * 1024

    public static func isHappLink(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix(scheme)
    }

    public static func parse(_ text: String) -> HappLink? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix(scheme) else { return nil }
        guard trimmed.utf8.count <= maxBytes else { return .unsupported }
        let rest = String(trimmed.dropFirst(scheme.count))
        let lowered = rest.lowercased()

        if lowered.hasPrefix("add/") {
            guard let inner = unwrapPayload(String(rest.dropFirst("add/".count))) else { return .unsupported }
            return .add(payload: inner)
        }
        if lowered.hasPrefix("crypt") {
            return .encrypted
        }
        if lowered == "routing/off" || lowered == "routing/off/" {
            return .routingOff
        }
        for (prefix, activate) in [("routing/onadd/", true), ("routing/add/", false)] where lowered.hasPrefix(prefix) {
            let encoded = String(rest.dropFirst(prefix.count))
            guard let json = decodeBase64JSON(encoded) else { return .unsupported }
            return .routing(json: json, activate: activate)
        }
        return .unsupported
    }

    /// Returns the wrapped link for `happ://add/…`, otherwise `text` unchanged.
    public static func unwrapAdd(_ text: String) -> String {
        if case .add(let payload)? = parse(text) { return payload }
        return text
    }

    /// The inner payload, percent-decoded only when it is encoded as a whole (`https%3A%2F%2F…`):
    /// a raw link keeps its own escapes (`#%F0%9F…` in a remark). Nested `happ://` is refused.
    private static func unwrapPayload(_ raw: String) -> String? {
        var inner = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !inner.contains("://"), let decoded = inner.removingPercentEncoding, decoded.contains("://") {
            inner = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !inner.isEmpty, inner.contains("://"), !inner.lowercased().hasPrefix(scheme) else { return nil }
        return inner
    }

    /// Standard or URL-safe base64, padded or not, possibly percent-encoded (`%3D`), decoding to
    /// a UTF-8 JSON object.
    static func decodeBase64JSON(_ raw: String) -> String? {
        var s = (raw.removingPercentEncoding ?? raw).filter { !$0.isWhitespace }
        if let end = s.firstIndex(where: { $0 == "?" || $0 == "#" }) { s = String(s[..<end]) }
        s = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while s.hasSuffix("=") { s.removeLast() }
        guard !s.isEmpty, s.unicodeScalars.allSatisfy({ CharacterSet.alphanumerics.contains($0) && $0.isASCII || $0 == "+" || $0 == "/" }) else {
            return nil
        }
        let remainder = s.count % 4
        if remainder == 1 { return nil }
        if remainder > 0 { s += String(repeating: "=", count: 4 - remainder) }
        guard let data = Data(base64Encoded: s), data.count <= maxBytes,
              let json = String(data: data, encoding: .utf8) else { return nil }
        let trimmed = json.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") else { return nil }
        return trimmed
    }
}
