import BypassProbeCore
import Foundation
import VPNGuardSchema

/// `vless://` URI parser matching `src/vpnguard_core/vless_uri.py` 1:1.
public enum VlessURIParser {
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
        let (streamSettings, stream) = try ShareLinkParser.buildStreamSettings(
            getParam: link.getParam,
            host: link.host,
            label: "VLESS"
        )

        var userEntry: [String: JSONValue] = [
            "id": .string(uuidStr),
            "encryption": .string("none"),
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

        return [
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
            "allowInsecure": .bool(stream.allowInsecure),
            "rawUri": .string(trimmed),
            "xrayConfig": xrayConfig,
        ]
    }
}
