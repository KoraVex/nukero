import Foundation
import VPNGuardSchema

/// Shared share-link parsing (`vless://`, `trojan://`, `vmess://`, `ss://`) and Xray
/// `streamSettings` construction.
public enum ShareLinkParser {
    public typealias ParamGetter = (_ key: String, _ defaultValue: String) -> String

    /// Transports VPNGuard builds settings for.
    public static let supportedTransports: [String] = ["tcp", "ws", "grpc", "xhttp", "httpupgrade"]

    public struct ShareLink {
        public let userinfo: String
        public let host: String
        public let port: Int
        public let getParam: ParamGetter
        public let remark: String
    }

    public struct StreamInfo: Equatable, Sendable {
        public let transport: String
        public let security: String
        public let sni: String
        /// The link asked to skip certificate verification (`allowInsecure`/`insecure`); Xray 26
        /// cannot, so it is recorded and verification stays on (`TLSVerification`).
        public let insecureRequested: Bool
        /// The link carries a certificate pin (`pcs`/`pinSHA256`).
        public let pinned: Bool

        public var tlsOutcome: TLSVerification.Outcome {
            TLSVerification.Outcome(insecureRequested: insecureRequested, pinned: pinned)
        }
    }

    /// Tolerant percent-decoder matching Python's `urllib.parse.unquote` / `unquote_plus`:
    /// invalid `%` sequences are kept verbatim; invalid UTF-8 bytes decode via U+FFFD.
    public static func percentUnquote(_ input: String, plusAsSpace: Bool = false) -> String {
        let source = plusAsSpace ? input.replacingOccurrences(of: "+", with: " ") : input
        let bytes = Array(source.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count)
        var i = 0
        while i < bytes.count {
            if bytes[i] == 0x25, i + 2 < bytes.count,
               let hi = hexVal(bytes[i + 1]),
               let lo = hexVal(bytes[i + 2]) {
                out.append((hi << 4) | lo)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    /// Percent-encode a string matching Python's `urllib.parse.quote(s, safe=safe)`.
    public static func percentQuote(_ input: String, safe: String = "/") -> String {
        var safeBytes = Set<UInt8>(safe.utf8)
        // RFC 3986 unreserved characters always safe in urllib.parse.quote
        for b in UInt8(ascii: "A")...UInt8(ascii: "Z") { safeBytes.insert(b) }
        for b in UInt8(ascii: "a")...UInt8(ascii: "z") { safeBytes.insert(b) }
        for b in UInt8(ascii: "0")...UInt8(ascii: "9") { safeBytes.insert(b) }
        for ch in ["-", "_", ".", "~"] {
            if let b = ch.utf8.first { safeBytes.insert(b) }
        }
        let hexDigits: [UInt8] = Array("0123456789ABCDEF".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(input.utf8.count)
        for byte in input.utf8 {
            if safeBytes.contains(byte) {
                out.append(byte)
            } else {
                out.append(0x25) // '%'
                out.append(hexDigits[Int(byte >> 4)])
                out.append(hexDigits[Int(byte & 0x0F)])
            }
        }
        return String(decoding: out, as: UTF8.self)
    }

    private static func hexVal(_ b: UInt8) -> UInt8? {
        switch b {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return b - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return b - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return b - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    /// Case-insensitive first-value lookup over a URI query string (matches Python `parse_qs`).
    public static func queryGetter(_ query: String) -> ParamGetter {
        var pairs: [(String, [String])] = []
        var keyIndex: [String: Int] = [:]
        if !query.isEmpty {
            for part in query.split(separator: "&", omittingEmptySubsequences: false) {
                let segment = String(part)
                if segment.isEmpty { continue }
                guard let eqIdx = segment.firstIndex(of: "=") else {
                    // Python parse_qs(..., keep_blank_values=True): keeps bare keys with "" value
                    let k = percentUnquote(segment, plusAsSpace: true)
                    if let idx = keyIndex[k] {
                        pairs[idx].1.append("")
                    } else {
                        keyIndex[k] = pairs.count
                        pairs.append((k, [""]))
                    }
                    continue
                }
                let rawKey = String(segment[..<eqIdx])
                let rawVal = String(segment[segment.index(after: eqIdx)...])
                let k = percentUnquote(rawKey, plusAsSpace: true)
                let v = percentUnquote(rawVal, plusAsSpace: true)
                if let idx = keyIndex[k] {
                    pairs[idx].1.append(v)
                } else {
                    keyIndex[k] = pairs.count
                    pairs.append((k, [v]))
                }
            }
        }

        return { key, defaultValue in
            let lowered = key.lowercased()
            for (k, values) in pairs {
                if k.lowercased() == lowered, let first = values.first {
                    return percentUnquote(first, plusAsSpace: false).trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
            return defaultValue
        }
    }

    /// Case-insensitive lookup over an already-decoded JSON object (v2rayN VMess JSON).
    public static func dictGetter(_ values: [String: JSONValue]) -> ParamGetter {
        var lowered: [String: JSONValue] = [:]
        lowered.reserveCapacity(values.count)
        for (k, v) in values {
            lowered[k.lowercased()] = v
        }

        return { key, defaultValue in
            guard let val = lowered[key.lowercased()] else { return defaultValue }
            switch val {
            case .null, .object, .array:
                return defaultValue
            case .string(let s):
                let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? defaultValue : trimmed
            case .int(let i):
                return String(i)
            case .double(let d):
                let s = String(d).trimmingCharacters(in: .whitespacesAndNewlines)
                return s.isEmpty ? defaultValue : s
            case .bool(let b):
                return b ? "True" : "False"
            }
        }
    }

    public static func parsePort(_ raw: String, label: String, defaultPort: Int = 443) throws -> Int {
        if raw.isEmpty {
            return defaultPort
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = Int(trimmed) else {
            throw ServerCoreError.message("Invalid port in \(label) URI: '\(raw)'")
        }
        guard (1...65535).contains(port) else {
            throw ServerCoreError.message("Invalid port in \(label) URI: '\(raw)'")
        }
        return port
    }

    public static func splitHostPort(_ hostPort: String, label: String) throws -> (host: String, port: Int) {
        var hp = hostPort.trimmingCharacters(in: .whitespacesAndNewlines)
        while hp.hasSuffix("/") { hp.removeLast() }

        let hostRaw: String
        let portPart: String
        if hp.hasPrefix("[") {
            let afterBracket = String(hp.dropFirst())
            if let range = afterBracket.range(of: "]:") {
                hostRaw = String(afterBracket[..<range.lowerBound])
                portPart = String(afterBracket[range.upperBound...])
            } else {
                hostRaw = afterBracket
                portPart = ""
            }
        } else {
            if let colonIdx = hp.firstIndex(of: ":") {
                hostRaw = String(hp[..<colonIdx])
                portPart = String(hp[hp.index(after: colonIdx)...])
            } else {
                hostRaw = hp
                portPart = ""
            }
        }

        let host = hostRaw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            throw ServerCoreError.message("Invalid \(label) URI: host cannot be empty")
        }
        let port = try parsePort(portPart, label: label)
        return (host, port)
    }

    /// Split `scheme://userinfo@host:port[/]?query#remark`; userinfo is returned still quoted.
    public static func splitShareURI(_ uri: String, scheme: String, label: String) throws -> ShareLink {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "\(scheme)://"
        guard trimmed.lowercased().hasPrefix(prefix) else {
            throw ServerCoreError.message("Invalid URI scheme: must begin with '\(prefix)'")
        }

        let beforeHash: String
        let remark: String
        if let hashIdx = trimmed.firstIndex(of: "#") {
            beforeHash = String(trimmed[..<hashIdx])
            let remarkPart = String(trimmed[trimmed.index(after: hashIdx)...])
            remark = percentUnquote(remarkPart).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            beforeHash = trimmed
            remark = ""
        }

        let beforeQuery: String
        let queryPart: String
        if let qIdx = beforeHash.firstIndex(of: "?") {
            beforeQuery = String(beforeHash[..<qIdx])
            queryPart = String(beforeHash[beforeHash.index(after: qIdx)...])
        } else {
            beforeQuery = beforeHash
            queryPart = ""
        }

        let afterScheme = String(beforeQuery.dropFirst(prefix.count))
        guard let atIdx = afterScheme.lastIndex(of: "@") else {
            throw ServerCoreError.message("Invalid \(label) URI: missing '@' before the server address")
        }
        let userinfo = String(afterScheme[..<atIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let hostPort = String(afterScheme[afterScheme.index(after: atIdx)...])
        let (host, port) = try splitHostPort(hostPort, label: label)
        return ShareLink(
            userinfo: userinfo,
            host: host,
            port: port,
            getParam: queryGetter(queryPart),
            remark: remark.isEmpty ? "\(host):\(port)" : remark
        )
    }

    public static func normalizeTransport(_ raw: String) -> String {
        let t = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty || t == "raw" {
            return "tcp"
        }
        return t
    }

    public static func requireSupportedTransport(_ transport: String, label: String) throws {
        guard supportedTransports.contains(transport) else {
            throw ServerCoreError.message(
                "\(label): transport '\(transport)' is not supported (supported: \(supportedTransports.joined(separator: ", ")))"
            )
        }
    }

    public static func buildStreamSettings(
        getParam: ParamGetter,
        host: String,
        label: String,
        defaultSecurity: String = "none"
    ) throws -> (settings: [String: JSONValue], info: StreamInfo) {
        let transport = normalizeTransport(getParam("type", "tcp"))

        var security = getParam("security", defaultSecurity).lowercased()
        if security != "reality" && security != "tls" && security != "none" {
            security = "none"
        }

        let sni = getParam("sni", getParam("serverName", host))
        let fp = getParam("fp", getParam("fingerprint", "chrome"))
        let alpnRaw = getParam("alpn", "")
        let alpn: [String] = alpnRaw.isEmpty
            ? []
            : alpnRaw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }

        let tlsVerification: (settings: [String: JSONValue], insecureRequested: Bool) =
            security == "tls" ? try TLSVerification.linkSettings(getParam: getParam) : ([:], false)

        let pbk = getParam("pbk", getParam("publicKey", ""))
        let sid = getParam("sid", getParam("shortId", ""))
        let spx = getParam("spx", getParam("spiderX", "/"))

        let path = getParam("path", "/")
        let headerHost = getParam("host", sni.isEmpty ? host : sni)
        let mode = getParam("mode", transport == "xhttp" ? "auto" : "gun")
        let serviceName = getParam("serviceName", "")
        let authority = getParam("authority", sni.isEmpty ? host : sni)

        var extraDict: [String: JSONValue]? = nil
        let extraRaw = getParam("extra", "")
        if !extraRaw.isEmpty {
            if let parsed = try? JSONValue.parse(string: extraRaw), let obj = parsed.objectValue {
                extraDict = obj
            }
        }

        var streamSettings: [String: JSONValue] = [
            "network": .string(transport),
            "security": .string(security),
        ]

        if security == "reality" {
            guard !pbk.isEmpty else {
                throw ServerCoreError.message("\(label) Reality URI must include 'pbk' (publicKey)")
            }
            streamSettings["realitySettings"] = .object([
                "show": .bool(false),
                "fingerprint": .string(fp.isEmpty ? "chrome" : fp),
                "serverName": .string(sni),
                "publicKey": .string(pbk),
                "shortId": .string(sid),
                "spiderX": .string(spx.isEmpty ? "/" : spx),
            ])
        } else if security == "tls" {
            var tlsSettings: [String: JSONValue] = [
                "serverName": .string(sni),
                "fingerprint": .string(fp.isEmpty ? "chrome" : fp),
                "show": .bool(false),
            ]
            tlsSettings.merge(tlsVerification.settings) { _, pin in pin }
            if !alpn.isEmpty {
                tlsSettings["alpn"] = .array(alpn.map(JSONValue.string))
            } else if transport == "xhttp" {
                tlsSettings["alpn"] = .array([.string("h2"), .string("h3")])
            }
            streamSettings["tlsSettings"] = .object(tlsSettings)
        }

        switch transport {
        case "xhttp":
            var xhttpBlock: [String: JSONValue] = [
                "path": .string(path.isEmpty ? "/" : path),
                "host": .string(headerHost),
                "mode": .string(mode.isEmpty ? "auto" : mode),
            ]
            if let extraDict, !extraDict.isEmpty {
                xhttpBlock["extra"] = .object(extraDict)
            }
            streamSettings["xhttpSettings"] = .object(xhttpBlock)
        case "ws":
            streamSettings["wsSettings"] = .object([
                "path": .string(path.isEmpty ? "/" : path),
                "headers": .object(["Host": .string(headerHost)]),
            ])
        case "httpupgrade":
            streamSettings["httpupgradeSettings"] = .object([
                "path": .string(path.isEmpty ? "/" : path),
                "host": .string(headerHost),
            ])
        case "grpc":
            var grpcBlock: [String: JSONValue] = [
                "serviceName": .string(serviceName),
                "multiMode": .bool(mode.lowercased() == "multi"),
            ]
            if !authority.isEmpty {
                grpcBlock["authority"] = .string(authority)
            }
            streamSettings["grpcSettings"] = .object(grpcBlock)
        default:
            break
        }

        let fragmentParam = getParam("fragment", "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !fragmentParam.isEmpty {
            let fragMask = try XrayConfigBuilder.parseFragmentQueryParam(fragmentParam)
            streamSettings["finalmask"] = .object([
                "tcp": .array([fragMask]),
            ])
        }

        let info = StreamInfo(
            transport: transport,
            security: security,
            sni: sni,
            insecureRequested: tlsVerification.insecureRequested,
            pinned: tlsVerification.settings["pinnedPeerCertSha256"] != nil
        )
        return (streamSettings, info)
    }

    public static func containsControlChars(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            if scalar.value < 0x20 || scalar.value == 0x7F {
                return true
            }
        }
        return false
    }

    /// Validate UUID string accepting standard 36-char hyphenated or 32-char hex forms (matching Python `uuid.UUID`).
    public static func isValidUUID(_ value: String) -> Bool {
        if UUID(uuidString: value) != nil {
            return true
        }
        // Python uuid.UUID also accepts 32 hex chars without hyphens or wrapped in `{...}`
        var s = value
        if s.hasPrefix("{") && s.hasSuffix("}") {
            s = String(s.dropFirst().dropLast())
        }
        let stripped = s.replacingOccurrences(of: "-", with: "")
        guard stripped.count == 32 else { return false }
        return stripped.unicodeScalars.allSatisfy {
            ($0.value >= 0x30 && $0.value <= 0x39)
                || ($0.value >= 0x41 && $0.value <= 0x46)
                || ($0.value >= 0x61 && $0.value <= 0x66)
        }
    }
}
