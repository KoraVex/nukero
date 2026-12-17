import Foundation

/// A server typed in field by field («Добавить сервер → Вручную»).
///
/// The draft only assembles a standard share link (`vless://`, `trojan://`, `ss://`, `hysteria2://`)
/// which then goes through the ordinary `server import` path: the backend parsers stay the only
/// place that turns a link into an Xray config, so a hand-made server is validated exactly like
/// a pasted one. The checks here exist to point at the wrong field before the round trip.
public struct ManualServerDraft: Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable, Identifiable {
        case vless, trojan, shadowsocks, hysteria2
        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .vless: return "VLESS"
            case .trojan: return "Trojan"
            case .shadowsocks: return "Shadowsocks"
            case .hysteria2: return "Hysteria 2"
            }
        }

        public var defaultPort: String {
            switch self {
            case .shadowsocks: return "8388"
            default: return "443"
            }
        }
    }

    public enum Security: String, CaseIterable, Sendable, Identifiable {
        case reality, tls, none
        public var id: String { rawValue }
    }

    /// Transports `ShareLinkParser.supportedTransports` builds settings for.
    public static let transports = ["tcp", "ws", "grpc", "xhttp", "httpupgrade"]
    public static let fingerprints = ["chrome", "firefox", "safari", "ios", "edge", "random"]
    public static let flows = ["", "xtls-rprx-vision"]
    public static let xhttpModes = ["auto", "packet-up", "stream-up", "stream-one"]
    /// Ciphers `ShadowsocksURIParser.methods` accepts, in the order the form offers them.
    public static let shadowsocksMethods = [
        "2022-blake3-aes-128-gcm", "2022-blake3-aes-256-gcm", "2022-blake3-chacha20-poly1305",
        "aes-128-gcm", "aes-256-gcm", "chacha20-ietf-poly1305", "xchacha20-ietf-poly1305",
    ]
    /// The widest Hysteria 2 hop range PF accepts (`PFEgress.maxPortRangeSpan`, ADR 0008).
    public static let maxHopSpan = 10_000

    public var kind: Kind = .vless
    public var name: String = ""
    public var host: String = ""
    public var port: String = "443"
    /// VLESS UUID, Trojan / Shadowsocks password, Hysteria 2 auth.
    public var secret: String = ""
    public var flow: String = ""
    public var transport: String = "tcp"
    public var security: Security = .reality
    public var sni: String = ""
    public var fingerprint: String = "chrome"
    public var alpn: String = ""
    public var realityPublicKey: String = ""
    public var realityShortId: String = ""
    public var spiderX: String = ""
    public var path: String = ""
    public var hostHeader: String = ""
    public var serviceName: String = ""
    public var xhttpMode: String = "auto"
    /// SHA-256 pin(s) of the server certificate (`pcs`), for self-signed TLS / Hysteria 2.
    public var certPin: String = ""
    public var shadowsocksMethod: String = "2022-blake3-aes-128-gcm"
    public var obfsPassword: String = ""
    /// Hysteria 2 port hopping range, `20000-30000`.
    public var hopRange: String = ""

    public init(kind: Kind = .vless) {
        self.kind = kind
        self.port = kind.defaultPort
        self.security = kind == .vless ? .reality : .tls
    }

    public enum Field: String, Sendable, CaseIterable {
        case host, port, secret, sni, realityPublicKey, realityShortId, path, serviceName,
             certPin, obfsPassword, hopRange, name, security
    }

    public enum Problem: Equatable, Sendable {
        case required(Field)
        case invalid(Field)
        /// Trojan without TLS would send its password in the clear; the backend refuses it too.
        case trojanNeedsEncryption
        /// `xtls-rprx-vision` works only over raw TCP with TLS or REALITY.
        case visionNeedsTCP
        case hopRangeTooWide
    }

    /// Every problem, in form order; empty means `link()` succeeds.
    public func problems() -> [Problem] {
        var out: [Problem] = []
        let host = trimmed(self.host)
        if host.isEmpty {
            out.append(.required(.host))
        } else if !Self.isValidHost(host) {
            out.append(.invalid(.host))
        }
        if Self.portNumber(port) == nil { out.append(.invalid(.port)) }

        let secret = self.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        if secret.isEmpty {
            out.append(.required(.secret))
        } else if Self.hasControlCharacters(secret) || (kind == .vless && !Self.isUUID(secret)) {
            out.append(.invalid(.secret))
        }

        if !trimmed(name).isEmpty && Self.hasControlCharacters(name) { out.append(.invalid(.name)) }

        switch kind {
        case .vless, .trojan:
            if kind == .trojan && security == .none { out.append(.trojanNeedsEncryption) }
            if security == .reality {
                if trimmed(realityPublicKey).isEmpty {
                    out.append(.required(.realityPublicKey))
                } else if !Self.isBase64URLKey(trimmed(realityPublicKey)) {
                    out.append(.invalid(.realityPublicKey))
                }
                if !Self.isShortId(trimmed(realityShortId)) { out.append(.invalid(.realityShortId)) }
                if trimmed(sni).isEmpty { out.append(.required(.sni)) }
            }
            if !trimmed(sni).isEmpty && !Self.isValidHost(trimmed(sni)) { out.append(.invalid(.sni)) }
            if kind == .vless && !flow.isEmpty && (transport != "tcp" || security == .none) {
                out.append(.visionNeedsTCP)
            }
            if ["ws", "httpupgrade", "xhttp"].contains(transport) && !trimmed(path).isEmpty && !trimmed(path).hasPrefix("/") {
                out.append(.invalid(.path))
            }
            if security == .tls && !trimmed(certPin).isEmpty && (try? TLSPinning.normalizePins(trimmed(certPin))) == nil {
                out.append(.invalid(.certPin))
            }
        case .shadowsocks:
            break
        case .hysteria2:
            if !trimmed(sni).isEmpty && !Self.isValidHost(trimmed(sni)) { out.append(.invalid(.sni)) }
            if !trimmed(certPin).isEmpty && (try? TLSPinning.normalizePins(trimmed(certPin))) == nil {
                out.append(.invalid(.certPin))
            }
            if Self.hasControlCharacters(obfsPassword) { out.append(.invalid(.obfsPassword)) }
            let range = trimmed(hopRange)
            if !range.isEmpty {
                if let (start, end) = Self.portRange(range) {
                    if end - start > Self.maxHopSpan { out.append(.hopRangeTooWide) }
                } else {
                    out.append(.invalid(.hopRange))
                }
            }
        }
        return out
    }

    public var isValid: Bool { problems().isEmpty }

    /// The share link for `server import`, or nil while `problems()` is not empty.
    public func link() -> String? {
        guard isValid, let portNumber = Self.portNumber(port) else { return nil }
        let host = trimmed(self.host).lowercased()
        let secret = self.secret.trimmingCharacters(in: .whitespacesAndNewlines)
        let remark = trimmed(name).isEmpty ? "" : "#" + Self.encode(trimmed(name), allowed: .urlFragmentAllowed)

        switch kind {
        case .vless:
            var query: [(String, String)] = [("encryption", "none")]
            if !flow.isEmpty { query.append(("flow", flow)) }
            query += streamQuery()
            return "vless://\(secret.lowercased())@\(host):\(portNumber)?\(Self.queryString(query))\(remark)"
        case .trojan:
            return "trojan://\(Self.encode(secret, allowed: Self.userinfoAllowed))@\(host):\(portNumber)?\(Self.queryString(streamQuery()))\(remark)"
        case .shadowsocks:
            // SIP002: base64url(method:password) without padding, no plugin.
            let credentials = Data("\(shadowsocksMethod):\(secret)".utf8).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
            return "ss://\(credentials)@\(host):\(portNumber)\(remark)"
        case .hysteria2:
            var query: [(String, String)] = []
            if !trimmed(sni).isEmpty { query.append(("sni", trimmed(sni))) }
            if !obfsPassword.isEmpty {
                query.append(("obfs", "salamander"))
                query.append(("obfs-password", obfsPassword))
            }
            if !trimmed(hopRange).isEmpty, let (start, end) = Self.portRange(trimmed(hopRange)) {
                query.append(("mport", "\(start)-\(end)"))
            }
            if !trimmed(certPin).isEmpty { query.append(("pcs", trimmed(certPin))) }
            let q = query.isEmpty ? "" : "?" + Self.queryString(query)
            return "hysteria2://\(Self.encode(secret, allowed: Self.userinfoAllowed))@\(host):\(portNumber)\(q)\(remark)"
        }
    }

    // MARK: - Query

    private func streamQuery() -> [(String, String)] {
        var q: [(String, String)] = [("type", transport), ("security", security.rawValue)]
        if security != .none {
            if !trimmed(sni).isEmpty { q.append(("sni", trimmed(sni))) }
            q.append(("fp", fingerprint))
            let alpnValue = trimmed(alpn)
            if !alpnValue.isEmpty && security == .tls { q.append(("alpn", alpnValue)) }
        }
        if security == .reality {
            q.append(("pbk", trimmed(realityPublicKey)))
            if !trimmed(realityShortId).isEmpty { q.append(("sid", trimmed(realityShortId))) }
            if !trimmed(spiderX).isEmpty { q.append(("spx", trimmed(spiderX))) }
        }
        if security == .tls && !trimmed(certPin).isEmpty { q.append(("pcs", trimmed(certPin))) }
        switch transport {
        case "ws", "httpupgrade":
            q.append(("path", trimmed(path).isEmpty ? "/" : trimmed(path)))
            if !trimmed(hostHeader).isEmpty { q.append(("host", trimmed(hostHeader))) }
        case "xhttp":
            q.append(("path", trimmed(path).isEmpty ? "/" : trimmed(path)))
            if !trimmed(hostHeader).isEmpty { q.append(("host", trimmed(hostHeader))) }
            q.append(("mode", xhttpMode))
        case "grpc":
            if !trimmed(serviceName).isEmpty { q.append(("serviceName", trimmed(serviceName))) }
        default:
            break
        }
        return q
    }

    private static let userinfoAllowed: CharacterSet = {
        var set = CharacterSet.alphanumerics.intersection(CharacterSet(charactersIn: Unicode.Scalar(0)..<Unicode.Scalar(128)))
        set.insert(charactersIn: "-._~")
        return set
    }()

    private static let queryValueAllowed: CharacterSet = userinfoAllowed.union(CharacterSet(charactersIn: "/,"))

    private static func queryString(_ pairs: [(String, String)]) -> String {
        pairs.map { "\($0.0)=\(encode($0.1, allowed: queryValueAllowed))" }.joined(separator: "&")
    }

    private static func encode(_ value: String, allowed: CharacterSet) -> String {
        value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private func trimmed(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Validation helpers

    static func portNumber(_ raw: String) -> Int? {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, t.allSatisfy(\.isASCII), let n = Int(t), (1...65535).contains(n) else { return nil }
        return n
    }

    static func portRange(_ raw: String) -> (Int, Int)? {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let start = portNumber(String(parts[0])),
              let end = portNumber(String(parts[1])),
              start < end else { return nil }
        return (start, end)
    }

    /// A DNS name (ASCII letters, digits, `-`, `.`) or an IPv4 literal. IPv6 literals are refused:
    /// Nukero is IPv4-only and pins the relay by its IPv4 address (`nukero/egress`).
    static func isValidHost(_ raw: String) -> Bool {
        let host = raw.hasSuffix(".") ? String(raw.dropLast()) : raw
        guard !host.isEmpty, host.count <= 253 else { return false }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        return labels.allSatisfy { label in
            !label.isEmpty && label.count <= 63
                && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
                && label.first != "-" && label.last != "-"
        }
    }

    static func isUUID(_ raw: String) -> Bool {
        UUID(uuidString: raw) != nil
    }

    /// REALITY public keys are 32-byte X25519 keys in unpadded base64url (43 characters).
    static func isBase64URLKey(_ raw: String) -> Bool {
        raw.count == 43 && raw.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// Empty, or up to 16 hex digits of even length.
    static func isShortId(_ raw: String) -> Bool {
        raw.isEmpty || (raw.count <= 16 && raw.count % 2 == 0 && raw.allSatisfy(\.isHexDigit))
    }

    static func hasControlCharacters(_ raw: String) -> Bool {
        raw.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }
}
