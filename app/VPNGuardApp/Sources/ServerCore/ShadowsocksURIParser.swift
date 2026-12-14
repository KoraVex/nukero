import BypassProbeCore
import Foundation
import VPNGuardSchema

/// `ss://` Shadowsocks URI parser (SIP002 + legacy base64) matching `src/vpnguard_core/shadowsocks_uri.py` 1:1.
public enum ShadowsocksURIParser {
    /// Lower-case method name -> canonical Xray Shadowsocks method name.
    public static let methods: [String: String] = [
        "aes-128-gcm": "aes-128-gcm",
        "aes-256-gcm": "aes-256-gcm",
        "chacha20-poly1305": "chacha20-poly1305",
        "chacha20-ietf-poly1305": "chacha20-poly1305",
        "xchacha20-poly1305": "chacha20-poly1305",
        "xchacha20-ietf-poly1305": "chacha20-poly1305",
        "2022-blake3-aes-128-gcm": "2022-blake3-aes-128-gcm",
        "2022-blake3-aes-256-gcm": "2022-blake3-aes-256-gcm",
        "2022-blake3-chacha20-poly1305": "2022-blake3-chacha20-poly1305",
    ]

    /// Strict base64 / base64url decoder matching Python `base64.b64decode(raw, validate=True)`.
    static func strictBase64Decode(_ value: String) -> Data? {
        var raw = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        guard !raw.isEmpty else { return Data() }
        let rem = raw.count % 4
        if rem == 1 { return nil }
        if rem != 0 {
            raw += String(repeating: "=", count: 4 - rem)
        }
        // Validate strict alphabet (no stray characters or internal whitespace)
        var seenPad = false
        for b in raw.utf8 {
            if b == UInt8(ascii: "=") {
                seenPad = true
                continue
            }
            if seenPad { return nil }
            let ok = (b >= UInt8(ascii: "A") && b <= UInt8(ascii: "Z"))
                || (b >= UInt8(ascii: "a") && b <= UInt8(ascii: "z"))
                || (b >= UInt8(ascii: "0") && b <= UInt8(ascii: "9"))
                || b == UInt8(ascii: "+")
                || b == UInt8(ascii: "/")
            if !ok { return nil }
        }
        return Data(base64Encoded: raw)
    }

    private static func b64DecodeText(_ value: String) throws -> String {
        guard let data = strictBase64Decode(value),
              let text = String(data: data, encoding: .utf8) else {
            throw ServerCoreError.message("Invalid Shadowsocks URI: credentials are neither base64 nor method:password")
        }
        return text
    }

    private static func splitCredentials(_ userinfo: String) throws -> (method: String, password: String) {
        var decoded = ShareLinkParser.percentUnquote(userinfo)
        if !decoded.contains(":") {
            decoded = try b64DecodeText(decoded)
        }
        guard let colonIdx = decoded.firstIndex(of: ":") else {
            throw ServerCoreError.message("Invalid Shadowsocks URI: expected method:password credentials")
        }
        let method = String(decoded[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
        let password = String(decoded[decoded.index(after: colonIdx)...])
        guard !method.isEmpty, !password.isEmpty else {
            throw ServerCoreError.message("Invalid Shadowsocks URI: expected method:password credentials")
        }
        return (method, password)
    }

    public static func parse(_ uri: String, prober: BypassProbing? = nil) throws -> [String: JSONValue] {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("ss://") else {
            throw ServerCoreError.message("Invalid URI scheme: must begin with 'ss://'")
        }

        let beforeHash: String
        let remark: String
        if let hashIdx = trimmed.firstIndex(of: "#") {
            beforeHash = String(trimmed[..<hashIdx])
            let remarkPart = String(trimmed[trimmed.index(after: hashIdx)...])
            remark = ShareLinkParser.percentUnquote(remarkPart).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            beforeHash = trimmed
            remark = ""
        }

        let afterScheme = String(beforeHash.dropFirst(5))
        let body: String
        let query: String
        if let qIdx = afterScheme.firstIndex(of: "?") {
            body = String(afterScheme[..<qIdx])
            query = String(afterScheme[afterScheme.index(after: qIdx)...])
        } else {
            body = afterScheme
            query = ""
        }

        let getParam = ShareLinkParser.queryGetter(query)

        let userinfo: String
        let hostPort: String
        if let atIdx = body.lastIndex(of: "@") {
            userinfo = String(body[..<atIdx])
            hostPort = String(body[body.index(after: atIdx)...])
        } else {
            var trimmedBody = body
            while trimmedBody.hasSuffix("/") { trimmedBody.removeLast() }
            let decoded = try b64DecodeText(trimmedBody)
            guard let atIdx = decoded.lastIndex(of: "@") else {
                throw ServerCoreError.message("Invalid Shadowsocks URI: missing '@' before the server address")
            }
            let rawUserinfo = String(decoded[..<atIdx])
            userinfo = ShareLinkParser.percentQuote(rawUserinfo, safe: ":")
            hostPort = String(decoded[decoded.index(after: atIdx)...])
        }

        let (host, port) = try ShareLinkParser.splitHostPort(hostPort, label: "Shadowsocks")
        let (method, password) = try splitCredentials(userinfo)

        if !getParam("plugin", "").isEmpty {
            throw ServerCoreError.message("Shadowsocks plugins (SIP003, e.g. obfs or v2ray-plugin) are not supported")
        }
        guard let xrayMethod = methods[method.lowercased()] else {
            throw ServerCoreError.message(
                "Shadowsocks cipher '\(method)' is not supported; use an AEAD (aes-256-gcm, chacha20-ietf-poly1305) or a 2022-blake3 cipher"
            )
        }
        guard !ShareLinkParser.containsControlChars(password) else {
            throw ServerCoreError.message("Invalid Shadowsocks URI: password contains control characters")
        }

        let outbound: JSONValue = .object([
            "protocol": .string("shadowsocks"),
            "settings": .object([
                "servers": .array([
                    .object([
                        "address": .string(host),
                        "port": .int(Int64(port)),
                        "method": .string(xrayMethod),
                        "password": .string(password),
                        "level": .int(8),
                    ]),
                ]),
            ]),
            "streamSettings": .object([
                "network": .string("tcp"),
                "security": .string("none"),
            ]),
        ])

        var profile = try ServerProfileBuilder.parseXrayServerJSON(
            ["remarks": .string(remark.isEmpty ? "\(host):\(port)" : remark), "outbounds": .array([outbound])],
            prober: prober
        )
        profile["rawUri"] = .string(trimmed)
        return profile
    }
}
