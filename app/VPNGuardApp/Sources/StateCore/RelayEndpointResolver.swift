import CoreRuntime
import Darwin
import Foundation
import SysNetCore
import VPNGuardSchema

/// Active relay endpoint resolution and 0644 `active_server.json` metadata sync.
public enum RelayEndpointResolver {
    private static let ipv4Regex = try? NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)
    private static let portRegex = try? NSRegularExpression(pattern: #"\bport\s+(\d+)\b"#)

    public static func findServerById(store: [String: JSONValue]?, serverId: String?) -> [String: JSONValue]? {
        guard let store, let serverId, !serverId.isEmpty,
              let servers = store["servers"]?.arrayValue else {
            return nil
        }
        for item in servers {
            if let dict = item.objectValue, dict["id"]?.stringValue == serverId {
                return dict
            }
        }
        return nil
    }

    /// Return the server whose host:port the upstream daemon actually connects to.
    /// For a 2-hop Xray profile (`relayServerId`), returns the entry relay server.
    public static func effectiveEgressServer(
        store: [String: JSONValue]?,
        server: [String: JSONValue]
    ) -> [String: JSONValue] {
        guard let rawRelayId = server["relayServerId"]?.stringValue else {
            return server
        }
        let relayId = rawRelayId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !relayId.isEmpty,
              relayId != server["id"]?.stringValue,
              UpstreamEngineRegistry.engineForProtocol(server["protocol"]?.stringValue) == .xray else {
            return server
        }
        if let relay = findServerById(store: store, serverId: relayId),
           UpstreamEngineRegistry.engineForProtocol(relay["protocol"]?.stringValue) == .xray {
            return relay
        }
        return server
    }

    /// Extract upstream address and port from an Xray JSON config (preferring `relay-entry`).
    public static func extractXrayEndpoint(_ data: [String: JSONValue]) -> (address: String, port: Int) {
        guard let rawOutbounds = data["outbounds"]?.arrayValue else {
            return ("", 443)
        }
        let dicts = rawOutbounds.compactMap { $0.objectValue }
        let ordered = dicts.sorted { lhs, rhs in
            let lIsRelay = (lhs["tag"]?.stringValue?.lowercased() == "relay-entry")
            let rIsRelay = (rhs["tag"]?.stringValue?.lowercased() == "relay-entry")
            if lIsRelay == rIsRelay { return false }
            return lIsRelay
        }

        let skipProtos: Set<String> = ["freedom", "direct", "blackhole"]
        let skipTags: Set<String> = ["direct", "block"]

        for out in ordered {
            let proto = (out["protocol"]?.stringValue ?? "").lowercased()
            let tag = (out["tag"]?.stringValue ?? "").lowercased()
            if skipProtos.contains(proto) || skipTags.contains(tag) {
                continue
            }
            guard let settings = out["settings"]?.objectValue else { continue }
            if let vnext = settings["vnext"]?.arrayValue,
               let first = vnext.first?.objectValue,
               let addr = first["address"]?.stringValue {
                let port = first["port"]?.intValue ?? 443
                return (addr.trimmingCharacters(in: .whitespacesAndNewlines), port)
            }
            if let servers = settings["servers"]?.arrayValue,
               let first = servers.first?.objectValue,
               let addr = first["address"]?.stringValue {
                let port = first["port"]?.intValue ?? 443
                return (addr.trimmingCharacters(in: .whitespacesAndNewlines), port)
            }
            if let addr = settings["address"]?.stringValue {
                let port = settings["port"]?.intValue ?? 443
                return (addr.trimmingCharacters(in: .whitespacesAndNewlines), port)
            }
        }
        return ("", 443)
    }

    public static func getActiveRelayEndpoint(
        paths: VPNGuardPaths = .system,
        prober: BypassProbing? = nil
    ) -> (ips: [String], port: Int) {
        let prober = prober ?? BypassProbeClient(paths: paths)
        let fm = FileManager.default

        if fm.fileExists(atPath: paths.serversFilePath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: paths.serversFilePath)),
           let parsed = try? JSONValue.parse(data: data),
           let store = parsed.objectValue,
           let activeSrv = findServerById(store: store, serverId: store["activeId"]?.stringValue) {
            let egress = effectiveEgressServer(store: store, server: activeSrv)
            let port = egress["port"]?.intValue ?? 443
            let resolved = (egress["resolvedIps"]?.arrayValue ?? [])
                .compactMap { $0.stringValue }
                .filter { !$0.isEmpty }
            if !resolved.isEmpty {
                var validIps: [String] = []
                for candidate in resolved {
                    if isIPAddress(candidate) {
                        if !validIps.contains(candidate) { validIps.append(candidate) }
                    } else {
                        for ip in prober.resolveHostIPv4(candidate) where !validIps.contains(ip) {
                            validIps.append(ip)
                        }
                    }
                }
                if !validIps.isEmpty {
                    return (validIps, port)
                }
            }
            let host = (egress["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if !host.isEmpty {
                return (prober.resolveHostIPv4(host), port)
            }
        }

        if fm.fileExists(atPath: paths.xrayConfPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: paths.xrayConfPath)),
           let parsed = try? JSONValue.parse(data: data),
           let root = parsed.objectValue {
            let (addr, port) = extractXrayEndpoint(root)
            if !addr.isEmpty {
                return (prober.resolveHostIPv4(addr), port)
            }
        }

        if fm.fileExists(atPath: paths.pfEgressFile),
           let txt = try? String(contentsOfFile: paths.pfEgressFile, encoding: .utf8) {
            let ns = txt as NSString
            let range = NSRange(location: 0, length: ns.length)
            var ips: [String] = []
            if let ipv4Regex {
                for match in ipv4Regex.matches(in: txt, range: range) {
                    ips.append(ns.substring(with: match.range))
                }
            }
            if !ips.isEmpty {
                var port = 443
                if let portRegex,
                   let match = portRegex.firstMatch(in: txt, range: range),
                   match.numberOfRanges >= 2,
                   let r = Range(match.range(at: 1), in: txt),
                   let p = Int(txt[r]) {
                    port = p
                }
                return (ips, port)
            }
        }

        return ([], 443)
    }

    /// Parses an optional Hysteria 2 UDP port-hopping range (`"start-end"`) from a server profile.
    public static func extractPortRange(from server: [String: JSONValue]) -> (start: Int, end: Int)? {
        guard (server["protocol"]?.stringValue ?? "").lowercased() == "hysteria",
              let raw = server["portRange"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else {
            return nil
        }
        return try? PFEgress.validatePortRange(raw)
    }

    public static func getActiveRelayPortRange(paths: VPNGuardPaths = .system) -> (start: Int, end: Int)? {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.serversFilePath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: paths.serversFilePath)),
           let parsed = try? JSONValue.parse(data: data),
           let store = parsed.objectValue,
           let activeSrv = findServerById(store: store, serverId: store["activeId"]?.stringValue) {
            let egress = effectiveEgressServer(store: store, server: activeSrv)
            return extractPortRange(from: egress)
        }
        return nil
    }

    public static func getActiveRelayIP(
        paths: VPNGuardPaths = .system,
        prober: BypassProbing? = nil
    ) -> String {
        let (ips, _) = getActiveRelayEndpoint(paths: paths, prober: prober)
        if let first = ips.first {
            return first
        }
        if let data = try? Data(contentsOf: URL(fileURLWithPath: paths.activeServerMetaPath)),
           let parsed = try? JSONValue.parse(data: data),
           let ip = parsed["relayIp"]?.stringValue,
           !ip.isEmpty {
            return ip
        }
        return ""
    }

    public static func effectivePreferredId(store: [String: JSONValue]) -> String {
        let servers = store["servers"]?.arrayValue ?? []
        let ids = Set(servers.compactMap { $0.objectValue?["id"]?.stringValue })
        if let preferred = store["preferredId"]?.stringValue, ids.contains(preferred) {
            return preferred
        }
        return store["activeId"]?.stringValue ?? ""
    }

    /// Build the non-sensitive `active_server.json` metadata dictionary.
    public static func buildActiveServerMetadata(store: [String: JSONValue]) -> [String: JSONValue] {
        let rawActiveId = store["activeId"]?.stringValue
        let activeId: String? = (rawActiveId?.isEmpty == false) ? rawActiveId : nil
        var activeName: String?
        var relayIp: String?
        var relayPort = 443
        var relayPortRange: String?
        var relayServerId: String?
        var relayServerName: String?
        var engine = UpstreamEngineKind.xray

        if let activeSrv = findServerById(store: store, serverId: activeId) {
            activeName = activeSrv["name"]?.stringValue
            engine = UpstreamEngineRegistry.engineForProtocol(activeSrv["protocol"]?.stringValue)
            let egress = effectiveEgressServer(store: store, server: activeSrv)
            if egress["id"]?.stringValue != activeSrv["id"]?.stringValue {
                relayServerId = egress["id"]?.stringValue
                relayServerName = egress["name"]?.stringValue
            }
            let resolved = (egress["resolvedIps"]?.arrayValue ?? []).compactMap { $0.stringValue }.filter { !$0.isEmpty }
            relayIp = resolved.first ?? egress["host"]?.stringValue
            relayPort = egress["port"]?.intValue ?? 443
            if let range = extractPortRange(from: egress) {
                relayPortRange = "\(range.start)-\(range.end)"
            }
        }

        let preferred = effectivePreferredId(store: store)
        let serverCount = (store["servers"]?.arrayValue ?? []).filter { $0.objectValue != nil }.count

        return [
            "activeServerId": activeId.map(JSONValue.string) ?? .null,
            "activeServerName": activeName.map(JSONValue.string) ?? .null,
            "relayIp": relayIp.map(JSONValue.string) ?? .null,
            "relayPort": .int(Int64(relayPort)),
            "relayPortRange": relayPortRange.map(JSONValue.string) ?? .null,
            "relayServerId": relayServerId.map(JSONValue.string) ?? .null,
            "relayServerName": relayServerName.map(JSONValue.string) ?? .null,
            "engine": .string(engine.rawValue),
            "preferredServerId": preferred.isEmpty ? .null : .string(preferred),
            "serverCount": .int(Int64(serverCount)),
        ]
    }

    /// Persist non-sensitive active server metadata (`0644`) for unprivileged status queries.
    public static func syncActiveServerMetadata(
        store: [String: JSONValue]? = nil,
        paths: VPNGuardPaths = .system
    ) {
        let resolvedStore: [String: JSONValue]
        if let store {
            resolvedStore = store
        } else if let data = try? Data(contentsOf: URL(fileURLWithPath: paths.serversFilePath)),
                  let parsed = try? JSONValue.parse(data: data),
                  let obj = parsed.objectValue {
            resolvedStore = obj
        } else {
            return
        }

        let meta = buildActiveServerMetadata(store: resolvedStore)
        if let encoded = try? JSONValue.object(meta).encodeData(pretty: true, sortedKeys: true) {
            try? AtomicFile.write(encoded, to: paths.activeServerMetaPath, mode: 0o644)
        }
    }

    private static func isIPAddress(_ value: String) -> Bool {
        var v4 = in_addr()
        var v6 = in6_addr()
        return inet_pton(AF_INET, value, &v4) == 1 || inet_pton(AF_INET6, value, &v6) == 1
    }
}
