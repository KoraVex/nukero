import BypassProbeCore
import Foundation
import VPNGuardSchema

/// Server profile parsing from Xray JSON (strict port validation, insecure-TLS inspection,
/// fail-closed loopback inbounds & zero `freedom`/`direct` outbounds).
public enum ServerProfileBuilder {
    /// Strictly parse and validate a TCP/UDP port in 1..65535 (rejecting booleans and non-integers).
    public static func parseValidPort(_ raw: JSONValue?) throws -> Int {
        guard let raw else {
            throw ServerCoreError.message("Invalid server port: 'None' (expected integer 1..65535)")
        }
        let portVal: Int
        switch raw {
        case .bool(let b):
            throw ServerCoreError.message("Invalid server port: '\(b ? "True" : "False")' (expected integer 1..65535)")
        case .null:
            throw ServerCoreError.message("Invalid server port: 'None' (expected integer 1..65535)")
        case .int(let i):
            portVal = Int(i)
        case .string(let s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let parsed = Int(trimmed) else {
                throw ServerCoreError.message("Invalid server port: '\(s)' (expected integer 1..65535)")
            }
            portVal = parsed
        default:
            throw ServerCoreError.message("Invalid server port (expected integer 1..65535)")
        }
        guard (1...65535).contains(portVal) else {
            throw ServerCoreError.message("Server port out of range (1..65535): \(portVal)")
        }
        return portVal
    }

    public static func coerceAllowInsecureFlag(_ raw: JSONValue?) -> Bool {
        guard let raw else { return false }
        switch raw {
        case .bool(let b):
            return b
        case .int(let i):
            return i != 0
        case .string(let s):
            let lowered = s.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return lowered == "1" || lowered == "true" || lowered == "yes"
        default:
            return false
        }
    }

    public static func isServerProfileInsecure(_ server: [String: JSONValue]) -> Bool {
        if coerceAllowInsecureFlag(server["allowInsecure"]) {
            return true
        }
        if let xc = server["xrayConfig"]?.objectValue,
           let outbounds = xc["outbounds"]?.arrayValue {
            for item in outbounds {
                guard let out = item.objectValue,
                      let stream = out["streamSettings"]?.objectValue,
                      (stream["security"]?.stringValue ?? "").lowercased() == "tls",
                      let tls = stream["tlsSettings"]?.objectValue else { continue }
                if coerceAllowInsecureFlag(tls["allowInsecure"]) {
                    return true
                }
            }
        }
        return false
    }

    /// Parse a JSON object containing Xray `outbounds` (or a single outbound dict) into a
    /// strictly isolated VPNGuard server profile.
    public static func parseXrayServerJSON(
        _ data: [String: JSONValue],
        defaultName: String = "Imported Profile",
        prober: BypassProbing? = nil
    ) throws -> [String: JSONValue] {
        let remarks: String
        if let r = data["remarks"]?.stringValue, !r.isEmpty {
            remarks = r
        } else if let n = data["name"]?.stringValue, !n.isEmpty {
            remarks = n
        } else {
            remarks = defaultName
        }

        var outbounds = data["outbounds"]?.arrayValue ?? []
        if outbounds.isEmpty && data["protocol"] != nil {
            outbounds = [.object(data)]
        }

        if let routingCfg = data["routing"]?.objectValue,
           let balancers = routingCfg["balancers"]?.arrayValue,
           !balancers.isEmpty {
            throw ServerCoreError.message("Multi-outbound routing balancers are not supported; please import a single-server profile")
        }

        let supportedProtos: Set<String> = ["vless", "vmess", "trojan", "shadowsocks", "socks", "http", "hysteria"]
        var proxyOutbounds: [[String: JSONValue]] = []
        for item in outbounds {
            guard let out = item.objectValue else { continue }
            let proto = (out["protocol"]?.stringValue ?? "").lowercased()
            let tag = (out["tag"]?.stringValue ?? "").lowercased()
            if proto == "freedom" || proto == "direct" || tag == "direct" {
                continue
            }
            if supportedProtos.contains(proto) {
                proxyOutbounds.append(out)
            }
        }

        guard !proxyOutbounds.isEmpty else {
            throw ServerCoreError.message("Could not find a valid proxy outbound (vless/vmess/trojan/shadowsocks)")
        }
        guard proxyOutbounds.count == 1 else {
            throw ServerCoreError.message("Multiple proxy outbounds detected; VPNGuard supports only a single upstream proxy outbound per profile")
        }

        var proxyOutbound = proxyOutbounds[0]
        proxyOutbound.removeValue(forKey: "sendThrough")

        if let streamCheck = proxyOutbound["streamSettings"]?.objectValue,
           let sockopt = streamCheck["sockopt"]?.objectValue,
           let dialer = sockopt["dialerProxy"],
           dialer != .null,
           !(dialer.stringValue?.isEmpty ?? false) {
            throw ServerCoreError.message("Chained proxy via streamSettings.sockopt.dialerProxy is not supported")
        }

        var settings = proxyOutbound["settings"]?.objectValue ?? [:]
        var host = ""
        var port = 443
        var flow = ""

        if var vnext = settings["vnext"]?.arrayValue,
           var first = vnext.first?.objectValue,
           let rawAddr = first["address"] {
            host = stringifiedAddress(rawAddr).trimmingCharacters(in: .whitespacesAndNewlines)
            port = try parseValidPort(first["port"] ?? .int(443))
            first["port"] = .int(Int64(port))
            if let users = first["users"]?.arrayValue,
               let firstUser = users.first?.objectValue {
                flow = firstUser["flow"]?.stringValue ?? ""
                if (proxyOutbound["protocol"]?.stringValue ?? "").lowercased() == "vless",
                   let enc = firstUser["encryption"]?.stringValue {
                    _ = try VlessURIParser.validateEncryption(enc)
                }
            }
            vnext[0] = .object(first)
            settings["vnext"] = .array(vnext)
            proxyOutbound["settings"] = .object(settings)
        } else if var servers = settings["servers"]?.arrayValue,
                  var first = servers.first?.objectValue,
                  let rawAddr = first["address"] {
            host = stringifiedAddress(rawAddr).trimmingCharacters(in: .whitespacesAndNewlines)
            port = try parseValidPort(first["port"] ?? .int(443))
            first["port"] = .int(Int64(port))
            servers[0] = .object(first)
            settings["servers"] = .array(servers)
            proxyOutbound["settings"] = .object(settings)
        } else if let rawAddr = settings["address"] {
            host = stringifiedAddress(rawAddr).trimmingCharacters(in: .whitespacesAndNewlines)
            port = try parseValidPort(settings["port"] ?? .int(443))
            settings["port"] = .int(Int64(port))
            proxyOutbound["settings"] = .object(settings)
        }

        guard !host.isEmpty else {
            throw ServerCoreError.message("Proxy outbound has missing or empty address")
        }

        let stream = proxyOutbound["streamSettings"]?.objectValue ?? [:]
        let transport = stream["network"]?.stringValue ?? "tcp"
        let security = stream["security"]?.stringValue ?? "none"
        var sni = ""
        var allowInsecure = false
        if security == "reality" {
            sni = stream["realitySettings"]?.objectValue?["serverName"]?.stringValue ?? ""
        } else if security == "tls" {
            if let tlsCfg = stream["tlsSettings"]?.objectValue {
                sni = tlsCfg["serverName"]?.stringValue ?? ""
                allowInsecure = coerceAllowInsecureFlag(tlsCfg["allowInsecure"])
            }
        }

        proxyOutbound["tag"] = .string("proxy")

        let xrayConfig: JSONValue = .object([
            "log": XrayConfigBuilder.canonicalLogConfig(),
            "inbounds": .array(XrayConfigBuilder.canonicalInbounds()),
            "outbounds": .array([.object(proxyOutbound), XrayConfigBuilder.canonicalBlockOutbound()]),
            "routing": XrayConfigBuilder.canonicalRouting(),
        ])

        let resolvedProber = prober ?? BypassProbeClient()
        let resolvedIPs = resolvedProber.resolveHostIPv4(host)

        let proto = (proxyOutbound["protocol"]?.stringValue ?? "vless").lowercased()
        if proto == "socks" || proto == "http" {
            try SocksURIParser.validateProxyHost(host, resolvedIPs: resolvedIPs)
        }
        return [
            "id": .string(UUID().uuidString.lowercased()),
            "name": .string(remarks),
            "protocol": .string(proto),
            "host": .string(host),
            "resolvedIps": .array(resolvedIPs.map(JSONValue.string)),
            "port": .int(Int64(port)),
            "transport": .string(transport),
            "security": .string(security),
            "sni": .string(sni),
            "flow": .string(flow),
            "allowInsecure": .bool(allowInsecure),
            "rawUri": .string(""),
            "xrayConfig": xrayConfig,
        ]
    }

    private static func stringifiedAddress(_ value: JSONValue) -> String {
        switch value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        default: return ""
        }
    }
}
