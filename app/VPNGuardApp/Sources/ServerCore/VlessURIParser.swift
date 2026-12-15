import BypassProbeCore
import Foundation
import VPNGuardSchema

/// `vless://` URI parser.
public enum VlessURIParser {
    public static let maxEncryptionLength = 4096

    /// Validates VLESS `encryption` value (`none` or Xray ML-KEM-768/X25519PQ format).
    /// Prevents Xray `run -test` panics on malformed strings while supporting ~1.6 KiB PQ keys.
    public static func validateEncryption(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed == "none" {
            return "none"
        }
        guard trimmed.utf8.count <= maxEncryptionLength else {
            throw ServerCoreError.message("VLESS encryption parameter exceeds \(maxEncryptionLength) bytes")
        }
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 0x30 && v <= 0x39) // 0-9
                || (v >= 0x41 && v <= 0x5A) // A-Z
                || (v >= 0x61 && v <= 0x7A) // a-z
                || v == 0x2E || v == 0x5F || v == 0x2D // . _ -
            if !ok {
                throw ServerCoreError.message("VLESS encryption parameter contains invalid characters")
            }
        }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 4 else {
            throw ServerCoreError.message("Invalid VLESS encryption format (expected mlkem768x25519plus.<mode>.<rtt>.<key>)")
        }
        guard parts[0] == "mlkem768x25519plus" else {
            throw ServerCoreError.message("Unsupported VLESS encryption scheme '\(parts[0])'")
        }
        guard ["native", "xorpub", "random"].contains(parts[1]) else {
            throw ServerCoreError.message("Unsupported VLESS encryption mode '\(parts[1])'")
        }
        let rttOrPadding = parts[2]
        let isValidRtt = rttOrPadding == "0rtt" || rttOrPadding == "1rtt" || isValidPaddingToken(rttOrPadding)
        guard isValidRtt else {
            throw ServerCoreError.message("Invalid VLESS encryption RTT/padding token '\(rttOrPadding)'")
        }
        // Remaining segments: optional padding tokens followed by at least one base64url key (>= 32 chars).
        var keyCount = 0
        for seg in parts[3...] {
            guard !seg.isEmpty else {
                throw ServerCoreError.message("Empty segment in VLESS encryption parameter")
            }
            if isValidPaddingToken(seg) {
                continue
            }
            guard seg.count >= 32, isValidBase64URL(seg) else {
                throw ServerCoreError.message("Invalid key segment in VLESS encryption parameter")
            }
            keyCount += 1
        }
        guard keyCount >= 1 else {
            throw ServerCoreError.message("VLESS encryption parameter is missing a public key segment")
        }
        return trimmed
    }

    private static func isValidPaddingToken(_ token: String) -> Bool {
        let pieces = token.split(separator: "-", omittingEmptySubsequences: false)
        guard pieces.count == 3 else { return false }
        return pieces.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    private static func isValidBase64URL(_ seg: String) -> Bool {
        var b64 = seg.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem == 1 { return false }
        if rem > 0 { b64.append(String(repeating: "=", count: 4 - rem)) }
        return Data(base64Encoded: b64) != nil
    }

    public static func parse(_ uri: String, prober: BypassProbing? = nil) throws -> [String: JSONValue] {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("vless://") else {
            throw ServerCoreError.message("Invalid URI scheme: must begin with 'vless://'")
        }

        let link = try ShareLinkParser.splitShareURI(trimmed, scheme: "vless", label: "VLESS")
        let uuidStr = ShareLinkParser.percentUnquote(link.userinfo).trimmingCharacters(in: .whitespacesAndNewlines)
        guard ShareLinkParser.isValidUUID(uuidStr) else {
            throw ServerCoreError.message("Invalid UUID in VLESS URI")
        }

        let flow = link.getParam("flow", "")
        let encryption = try validateEncryption(link.getParam("encryption", "none"))
        let (streamSettings, stream) = try ShareLinkParser.buildStreamSettings(
            getParam: link.getParam,
            host: link.host,
            label: "VLESS"
        )

        var userEntry: [String: JSONValue] = [
            "id": .string(uuidStr),
            "encryption": .string(encryption),
            "level": .int(8),
        ]
        if !flow.isEmpty {
            userEntry["flow"] = .string(flow)
        }

        let proxyOutbound: JSONValue = .object([
            "tag": .string("proxy"),
            "protocol": .string("vless"),
            "settings": .object([
                "vnext": .array([
                    .object([
                        "address": .string(link.host),
                        "port": .int(Int64(link.port)),
                        "users": .array([.object(userEntry)]),
                    ]),
                ]),
            ]),
            "streamSettings": .object(streamSettings),
        ])

        let xrayConfig: JSONValue = .object([
            "log": XrayConfigBuilder.canonicalLogConfig(),
            "inbounds": .array(XrayConfigBuilder.canonicalInbounds()),
            "outbounds": .array([proxyOutbound, XrayConfigBuilder.canonicalBlockOutbound()]),
            "routing": XrayConfigBuilder.canonicalRouting(),
        ])

        let resolvedProber = prober ?? BypassProbeClient()
        let resolvedIPs = resolvedProber.resolveHostIPv4(link.host)

        var profile: [String: JSONValue] = [
            "id": .string(UUID().uuidString.lowercased()),
            "name": .string(link.remark),
            "protocol": .string("vless"),
            "host": .string(link.host),
            "resolvedIps": .array(resolvedIPs.map(JSONValue.string)),
            "port": .int(Int64(link.port)),
            "transport": .string(stream.transport),
            "security": .string(stream.security),
            "sni": .string(stream.sni),
            "flow": .string(flow),
            "rawUri": .string(trimmed),
            "xrayConfig": xrayConfig,
        ]
        TLSVerification.applyFlags(stream.tlsOutcome, to: &profile)
        return profile
    }
}
