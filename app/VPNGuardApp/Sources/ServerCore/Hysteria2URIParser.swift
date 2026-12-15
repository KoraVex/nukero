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

        // Hysteria 2 allows a multi-port authority (`host:20000-30000`, `host:443,20000-30000`).
        // Normalise it to a single dial port + hop range before the generic share-link split.
        let portSpec = try splitMultiPortAuthority(trimmed)
        let link = try ShareLinkParser.splitShareURI(portSpec.uri, scheme: scheme, label: "Hysteria 2")
        let auth = ShareLinkParser.percentUnquote(link.userinfo).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !auth.isEmpty else {
            throw ServerCoreError.message("Missing auth credential in Hysteria 2 URI")
        }

        let sniParam = link.getParam("sni", "")
        let sni = sniParam.isEmpty ? link.host : sniParam
        let tlsVerification = try TLSVerification.linkSettings(getParam: link.getParam)
        let obfs = link.getParam("obfs", "").lowercased()
        let obfsPassword = link.getParam("obfs-password", "")
        let mport = link.getParam("mport", "").trimmingCharacters(in: .whitespacesAndNewlines)

        var hopRangeRaw = portSpec.hopRange ?? ""
        if !mport.isEmpty {
            if !hopRangeRaw.isEmpty {
                let a = try PFEgress.validatePortRange(hopRangeRaw)
                let b = try PFEgress.validatePortRange(mport)
                guard a == b else {
                    throw ServerCoreError.message(
                        "Hysteria 2 URI has conflicting port ranges: '\(hopRangeRaw)' in the address and mport='\(mport)'"
                    )
                }
            }
            hopRangeRaw = mport
        }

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

        if !hopRangeRaw.isEmpty {
            let range = try PFEgress.validatePortRange(hopRangeRaw)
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
        tlsSettings.merge(tlsVerification.settings) { _, pin in pin }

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
            "rawUri": .string(trimmed),
            "xrayConfig": xrayConfig,
        ]
        TLSVerification.applyFlags(
            TLSVerification.Outcome(
                insecureRequested: tlsVerification.insecureRequested,
                pinned: tlsVerification.settings["pinnedPeerCertSha256"] != nil
            ),
            to: &profile
        )
        if !portRangeStr.isEmpty {
            profile["portRange"] = .string(portRangeStr)
        }
        return profile
    }

    /// Splits a Hysteria 2 multi-port authority into a URI with one dial port and the hop range.
    ///
    /// Accepted port specs (official Hysteria 2 server address syntax): `443`, `20000-30000`,
    /// `443,20000-30000`, `20000-30000,443`. The dial port is the single port when present,
    /// otherwise the range start. More than one range, or more than one single port, is rejected
    /// with a clear error instead of silently dialling only part of the set (PF egress pins one range).
    static func splitMultiPortAuthority(_ uri: String) throws -> (uri: String, hopRange: String?) {
        guard let schemeEnd = uri.range(of: "://") else { return (uri, nil) }
        let afterScheme = uri[schemeEnd.upperBound...]
        let authorityEnd = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" || $0 == "#" }) ?? afterScheme.endIndex
        let authority = afterScheme[afterScheme.startIndex..<authorityEnd]
        let hostStart = authority.lastIndex(of: "@").map { authority.index(after: $0) } ?? authority.startIndex
        let hostPort = authority[hostStart...]

        let portStart: Substring.Index
        if hostPort.hasPrefix("[") {
            guard let close = hostPort.firstIndex(of: "]") else { return (uri, nil) }
            let after = hostPort.index(after: close)
            guard after < hostPort.endIndex, hostPort[after] == ":" else { return (uri, nil) }
            portStart = hostPort.index(after: after)
        } else {
            guard let colon = hostPort.lastIndex(of: ":") else { return (uri, nil) }
            portStart = hostPort.index(after: colon)
        }
        let spec = String(hostPort[portStart...])
        guard spec.contains("-") || spec.contains(",") else { return (uri, nil) }

        var singles: [Int] = []
        var ranges: [String] = []
        for rawPart in spec.split(separator: ",", omittingEmptySubsequences: false) {
            let part = rawPart.trimmingCharacters(in: .whitespaces)
            if part.contains("-") {
                let r = try PFEgress.validatePortRange(part)
                ranges.append("\(r.start)-\(r.end)")
            } else if let p = Int(part), (1...65535).contains(p) {
                singles.append(p)
            } else {
                throw ServerCoreError.message("Invalid port '\(part)' in Hysteria 2 URI")
            }
        }
        guard ranges.count <= 1, singles.count <= 1 else {
            throw ServerCoreError.message(
                "Hysteria 2 URI port list '\(spec)' is not supported: use one port and/or one range (e.g. 443,20000-30000)"
            )
        }
        let hopRange = ranges.first
        let dialPort: Int
        if let single = singles.first {
            dialPort = single
        } else if let range = hopRange, let start = Int(range.split(separator: "-")[0]) {
            dialPort = start
        } else {
            throw ServerCoreError.message("Invalid port list '\(spec)' in Hysteria 2 URI")
        }
        let rebuilt = String(uri[uri.startIndex..<portStart]) + String(dialPort) + String(uri[authorityEnd...])
        return (rebuilt, hopRange)
    }
}
