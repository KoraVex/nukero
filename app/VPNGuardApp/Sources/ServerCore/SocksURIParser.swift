import BypassProbeCore
import Foundation
import VPNGuardSchema

/// Parser for `socks://`, `socks5://`, and `http://` upstream proxy URIs.
///
/// Enforces fail-closed SSRF filtering (rejects loopback, RFC1918, CGNAT, link-local,
/// multicast, reserved IPs, and `.local`/`.localhost` hostnames) on both the literal host
/// and all resolved IPv4 addresses.
public enum SocksURIParser {
    public static func validateProxyHost(_ host: String, resolvedIPs: [String]) throws {
        let lower = host.trimmingCharacters(in: CharacterSet(charactersIn: "[] ")).lowercased()
        guard !lower.isEmpty else {
            throw ServerCoreError.message("Proxy URI is missing a host")
        }
        if lower == "localhost" || lower.hasSuffix(".localhost") || lower.hasSuffix(".local") || lower.hasSuffix(".internal") {
            throw ServerCoreError.message("Proxy host '\(lower)' is not allowed (local/private hostname)")
        }
        if SubscriptionSSRF.isIPLiteral(lower) && SubscriptionSSRF.isForbiddenIP(lower) {
            throw ServerCoreError.message("Proxy host '\(lower)' is a private or reserved IP address")
        }
        for ip in resolvedIPs {
            if SubscriptionSSRF.isForbiddenIP(ip) {
                throw ServerCoreError.message("Proxy host '\(lower)' resolved to a private or reserved IP address")
            }
        }
    }

    public static func parse(_ uri: String, prober: BypassProbing? = nil) throws -> [String: JSONValue] {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        let scheme: String
        let xrayProto: String
        let defaultPort: Int
        let label: String
        if lower.hasPrefix("socks5://") {
            scheme = "socks5"
            xrayProto = "socks"
            defaultPort = 1080
            label = "SOCKS5"
        } else if lower.hasPrefix("socks://") {
            scheme = "socks"
            xrayProto = "socks"
            defaultPort = 1080
            label = "SOCKS5"
        } else if lower.hasPrefix("http://") {
            scheme = "http"
            xrayProto = "http"
            defaultPort = 8080
            label = "HTTP"
        } else {
            throw ServerCoreError.message("Invalid URI scheme: expected socks://, socks5://, or http://")
        }

        let afterScheme = String(trimmed.dropFirst(scheme.count + 3))
        let remark: String
        let beforeHash: String
        if let hashIdx = afterScheme.firstIndex(of: "#") {
            beforeHash = String(afterScheme[..<hashIdx])
            let rawRemark = String(afterScheme[afterScheme.index(after: hashIdx)...])
            remark = ShareLinkParser.percentUnquote(rawRemark).trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            beforeHash = afterScheme
            remark = ""
        }

        // Strip optional query/path
        let authority: String
        if let qIdx = beforeHash.firstIndex(of: "?") {
            authority = String(beforeHash[..<qIdx])
        } else if let sIdx = beforeHash.firstIndex(of: "/") {
            authority = String(beforeHash[..<sIdx])
        } else {
            authority = beforeHash
        }

        guard !authority.isEmpty else {
            throw ServerCoreError.message("Empty \(label) URI authority")
        }

        let rawUserinfo: String?
        let hostPort: String
        if let atIdx = authority.lastIndex(of: "@") {
            rawUserinfo = String(authority[..<atIdx])
            hostPort = String(authority[authority.index(after: atIdx)...])
        } else {
            rawUserinfo = nil
            hostPort = authority
        }

        let (host, port) = try parseHostPort(hostPort, defaultPort: defaultPort, label: label)

        var username: String? = nil
        var password: String? = nil
        if let rawUserinfo, !rawUserinfo.isEmpty {
            let decodedCreds: String
            if rawUserinfo.contains(":") {
                decodedCreds = rawUserinfo
            } else if let b64 = decodeBase64Flexible(rawUserinfo), b64.contains(":") {
                decodedCreds = b64
            } else {
                decodedCreds = rawUserinfo
            }
            if let colonIdx = decodedCreds.firstIndex(of: ":") {
                username = ShareLinkParser.percentUnquote(String(decodedCreds[..<colonIdx]))
                password = ShareLinkParser.percentUnquote(String(decodedCreds[decodedCreds.index(after: colonIdx)...]))
            } else {
                username = ShareLinkParser.percentUnquote(decodedCreds)
                password = ""
            }
        }

        let resolvedProber = prober ?? BypassProbeClient()
        let resolvedIPs = resolvedProber.resolveHostIPv4(host)
        try validateProxyHost(host, resolvedIPs: resolvedIPs)

        var serverObj: [String: JSONValue] = [
            "address": .string(host),
            "port": .int(Int64(port)),
        ]
        if let username, !username.isEmpty {
            serverObj["users"] = .array([
                .object([
                    "user": .string(username),
                    "pass": .string(password ?? ""),
                ]),
            ])
        }

        let proxyOutbound: JSONValue = .object([
            "tag": .string("proxy"),
            "protocol": .string(xrayProto),
            "settings": .object([
                "servers": .array([.object(serverObj)]),
            ]),
            "streamSettings": .object([
                "network": .string("tcp"),
                "security": .string("none"),
            ]),
        ])

        let xrayConfig: JSONValue = .object([
            "log": XrayConfigBuilder.canonicalLogConfig(),
            "inbounds": .array(XrayConfigBuilder.canonicalInbounds()),
            "outbounds": .array([proxyOutbound, XrayConfigBuilder.canonicalBlockOutbound()]),
            "routing": XrayConfigBuilder.canonicalRouting(),
        ])

        let displayName = remark.isEmpty ? "\(label) \(host):\(port)" : remark

        return [
            "id": .string(UUID().uuidString.lowercased()),
            "name": .string(displayName),
            "protocol": .string(xrayProto),
            "host": .string(host),
            "resolvedIps": .array(resolvedIPs.map(JSONValue.string)),
            "port": .int(Int64(port)),
            "transport": .string("tcp"),
            "security": .string("none"),
            "sni": .string(""),
            "flow": .string(""),
            "allowInsecure": .bool(false),
            "rawUri": .string(trimmed),
            "xrayConfig": xrayConfig,
        ]
    }

    private static func parseHostPort(_ raw: String, defaultPort: Int, label: String) throws -> (String, Int) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ServerCoreError.message("Missing host in \(label) URI")
        }
        if trimmed.hasPrefix("[") {
            guard let closeIdx = trimmed.firstIndex(of: "]") else {
                throw ServerCoreError.message("Malformed IPv6 host in \(label) URI")
            }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let rest = String(trimmed[trimmed.index(after: closeIdx)...])
            if rest.isEmpty {
                return (host, defaultPort)
            }
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port) else {
                throw ServerCoreError.message("Invalid port in \(label) URI")
            }
            return (host, port)
        }
        if let colonIdx = trimmed.lastIndex(of: ":") {
            let host = String(trimmed[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            let portStr = String(trimmed[trimmed.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else {
                throw ServerCoreError.message("Empty host in \(label) URI")
            }
            guard let port = Int(portStr), (1...65535).contains(port) else {
                throw ServerCoreError.message("Invalid port '\(portStr)' in \(label) URI (expected 1..65535)")
            }
            return (host, port)
        }
        return (trimmed, defaultPort)
    }

    private static func decodeBase64Flexible(_ raw: String) -> String? {
        var cleaned = raw
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = cleaned.count % 4
        if rem == 1 { return nil }
        if rem > 0 { cleaned.append(String(repeating: "=", count: 4 - rem)) }
        guard let data = Data(base64Encoded: cleaned) else { return nil }
        return String(data: data, encoding: .utf8)
    }
}
