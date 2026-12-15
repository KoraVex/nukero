import BypassProbeCore
import Foundation
import SysNetCore
import VPNGuardSchema

/// Parser for `hysteria2://` and `hy2://` share URIs (ADR 0008).
///
/// Builds native Xray 26.11.9 `protocol: "hysteria"` outbound with optional
/// Salamander (`finalmask.udp[].type = "salamander"`) and port hopping
/// (`finalmask.udp[].type = "udphop"`, `mode: "intervalremote"`, `remotePorts`).
public enum Hysteria2URIParser {
    public static func parse(_ uri: String, prober: BypassProbing? = nil) throws -> [String: JSONValue] {
        let trimmed = uri.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let scheme: String
        if lower.hasPrefix("hysteria2://") {
            scheme = "hysteria2"
        } else if lower.hasPrefix("hy2://") {
            scheme = "hy2"
        } else {
            throw ServerCoreError.message("Invalid URI scheme: must begin with 'hysteria2://' or 'hy2://'")
        }

        let link = try ShareLinkParser.splitShareURI(trimmed, scheme: scheme, label: "Hysteria 2")
        let auth = ShareLinkParser.percentUnquote(link.userinfo).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !auth.isEmpty else {
            throw ServerCoreError.message("Missing auth credential in Hysteria 2 URI")
        }

        let sniParam = link.getParam("sni", "")
        let sni = sniParam.isEmpty ? link.host : sniParam
        let insecureRaw = link.getParam("insecure", "0").lowercased()
        let allowInsecure = ["1", "true", "yes"].contains(insecureRaw)
        let obfs = link.getParam("obfs", "").lowercased()
        let obfsPassword = link.getParam("obfs-password", "")
        let mport = link.getParam("mport", "").trimmingCharacters(in: .whitespacesAndNewlines)

        var portRangeStr = ""
        var udpMasks: [JSONValue] = []

        if !obfs.isEmpty {
            guard obfs == "salamander" else {
                throw ServerCoreError.message("Unsupported Hysteria 2 obfs '\(obfs)' (only 'salamander' is supported)")
            }
            guard !obfsPassword.isEmpty else {
                throw ServerCoreError.message("Hysteria 2 obfs=salamander requires obfs-password")
            }
            udpMasks.append(.object([
                "type": .string("salamander"),
                "settings": .object([
                    "password": .string(obfsPassword),
                ]),
            ]))
        }

        if !mport.isEmpty {
            let range = try PFEgress.validatePortRange(mport)
            portRangeStr = "\(range.start)-\(range.end)"
            udpMasks.append(.object([
                "type": .string("udphop"),
                "settings": .object([
                    "mode": .string("intervalremote"),
                    "interval": .string("15-30"),
                    "remotePorts": .string(portRangeStr),
                ]),
            ]))
        }

        var tlsSettings: [String: JSONValue] = [
            "serverName": .string(sni),
        ]
        if allowInsecure {
            tlsSettings["allowInsecure"] = .bool(true)
        }

        var streamSettings: [String: JSONValue] = [
            "network": .string("hysteria"),
            "hysteriaSettings": .object([
                "version": .int(2),
                "auth": .string(auth),
            ]),
            "security": .string("tls"),
            "tlsSettings": .object(tlsSettings),
        ]
        if !udpMasks.isEmpty {
            streamSettings["finalmask"] = .object([
                "udp": .array(udpMasks),
            ])
        }

        let proxyOutbound: JSONValue = .object([
            "tag": .string("proxy"),
            "protocol": .string("hysteria"),
            "settings": .object([
                "version": .int(2),
                "address": .string(link.host),
                "port": .int(Int64(link.port)),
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
            "protocol": .string("hysteria"),
            "host": .string(link.host),
            "resolvedIps": .array(resolvedIPs.map(JSONValue.string)),
            "port": .int(Int64(link.port)),
            "transport": .string("hysteria"),
            "security": .string("tls"),
            "sni": .string(sni),
            "flow": .string(""),
            "allowInsecure": .bool(allowInsecure),
            "rawUri": .string(trimmed),
            "xrayConfig": xrayConfig,
        ]
        if !portRangeStr.isEmpty {
            profile["portRange"] = .string(portRangeStr)
        }
        return profile
    }
}
