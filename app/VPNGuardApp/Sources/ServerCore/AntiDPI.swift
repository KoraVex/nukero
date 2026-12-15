import Foundation
import StateCore
import VPNGuardSchema

/// Per-server anti-DPI masks (TLS Fragment, UDP Noise) in Xray `streamSettings.finalmask` (ADR 0008).
///
/// Source of truth is the server's `xrayConfig`; the user's explicit choice is also kept in the
/// profile's `antiDpi` override (`{"tlsFragment": {...}|null, "udpNoise": {...}|null}`) so a
/// subscription refresh, which replaces `xrayConfig` with the provider's, re-applies it instead of
/// silently dropping it. A key absent from the override means "keep whatever the provider sent".
public enum AntiDPI {
    public static let overrideKey = "antiDpi"

    private static let udpNetworks: Set<String> = ["hysteria", "kcp", "mkcp", "quic"]

    // MARK: - Inspection

    public static func applicability(of server: [String: JSONValue]) -> AntiDPIApplicability {
        guard UpstreamEngineRegistry.engineForServer(.object(server)) == .xray,
              let cfg = server["xrayConfig"]?.objectValue,
              let out = try? XrayConfigBuilder.primaryProxyOutbound(cfg) else {
            return .none
        }
        let proto = (out["protocol"]?.stringValue ?? "").lowercased()
        let stream = out["streamSettings"]?.objectValue ?? [:]
        let network = (stream["network"]?.stringValue ?? "tcp").lowercased()
        if proto == "hysteria" || udpNetworks.contains(network) {
            return .udp
        }
        // Plain SOCKS/HTTP proxies carry no TLS handshake to fragment.
        if proto == "socks" || proto == "http" {
            return .none
        }
        return .tcp
    }

    public static func info(for server: [String: JSONValue]) -> AntiDPIInfo {
        let kind = applicability(of: server)
        guard kind != .none,
              let cfg = server["xrayConfig"]?.objectValue,
              let out = try? XrayConfigBuilder.primaryProxyOutbound(cfg) else {
            return AntiDPIInfo(applicability: .none)
        }
        let stream = out["streamSettings"]?.objectValue ?? [:]
        let mask = stream["finalmask"]?.objectValue ?? [:]
        var fragment: TLSFragmentSettings?
        for item in mask["tcp"]?.arrayValue ?? [] {
            guard let m = item.objectValue, m["type"]?.stringValue == "fragment",
                  let st = m["settings"]?.objectValue else { continue }
            fragment = TLSFragmentSettings(
                packets: st["packets"]?.stringValue ?? "",
                length: st["length"]?.stringValue ?? "",
                interval: st["interval"]?.stringValue ?? ""
            )
        }
        var noise: UDPNoiseSettings?
        for item in mask["udp"]?.arrayValue ?? [] {
            guard let m = item.objectValue, m["type"]?.stringValue == "noise",
                  let first = m["settings"]?.objectValue?["noise"]?.arrayValue?.first?.objectValue else { continue }
            noise = UDPNoiseSettings(rand: first["rand"]?.stringValue ?? "", delay: first["delay"]?.stringValue ?? "")
        }
        let security = (stream["security"]?.stringValue ?? "").lowercased()
        return AntiDPIInfo(applicability: kind, tlsFragment: fragment, udpNoise: noise, reality: security == "reality")
    }

    public static func infoJSON(for server: [String: JSONValue]) -> JSONValue {
        let i = info(for: server)
        var obj: [String: JSONValue] = [
            "applicability": .string(i.applicability.rawValue),
            "reality": .bool(i.reality),
        ]
        obj["tlsFragment"] = i.tlsFragment.map {
            .object(["packets": .string($0.packets), "length": .string($0.length), "interval": .string($0.interval)])
        } ?? .null
        obj["udpNoise"] = i.udpNoise.map { .object(["rand": .string($0.rand), "delay": .string($0.delay)]) } ?? .null
        return .object(obj)
    }

    // MARK: - Mutation

    /// Validates an override object from the app (`server update --stdin` `antiDpi` request) against
    /// the server's transport. Only the two known keys, each an object or `null`, are accepted.
    public static func validatedOverride(
        _ raw: JSONValue,
        for server: [String: JSONValue]
    ) throws -> [String: JSONValue] {
        guard let obj = raw.objectValue, !obj.isEmpty else {
            throw ServerCoreError.message("antiDpi must be a non-empty JSON object")
        }
        let allowed: Set<String> = ["tlsFragment", "udpNoise"]
        if let unknown = obj.keys.first(where: { !allowed.contains($0) }) {
            throw ServerCoreError.message("Unknown antiDpi key '\(unknown)'")
        }
        let kind = applicability(of: server)
        if let frag = obj["tlsFragment"], frag != .null {
            guard kind == .tcp else {
                throw ServerCoreError.message("TLS Fragment applies only to TCP-based Xray transports")
            }
            _ = try fragmentMask(frag)
        }
        if let noise = obj["udpNoise"], noise != .null {
            guard kind == .udp else {
                throw ServerCoreError.message("UDP Noise applies only to UDP transports (Hysteria 2)")
            }
            _ = try noiseMask(noise)
        }
        if kind == .none {
            throw ServerCoreError.message("Anti-DPI masks are not available for this server type")
        }
        return obj
    }

    /// Applies an override to an Xray config in place (primary proxy outbound only, never `freedom`).
    public static func apply(_ override: [String: JSONValue], to config: inout [String: JSONValue]) throws {
        guard var outbounds = config["outbounds"]?.arrayValue,
              let idx = XrayConfigBuilder.primaryProxyOutboundIndex(config),
              var out = outbounds[idx].objectValue else {
            throw ServerCoreError.message("Xray config does not contain a valid proxy outbound")
        }
        var stream = out["streamSettings"]?.objectValue ?? [:]
        var mask = stream["finalmask"]?.objectValue ?? [:]

        if let frag = override["tlsFragment"] {
            var tcp = (mask["tcp"]?.arrayValue ?? []).filter { $0.objectValue?["type"]?.stringValue != "fragment" }
            if frag != .null {
                tcp.append(try fragmentMask(frag))
            }
            mask["tcp"] = tcp.isEmpty ? nil : .array(tcp)
        }
        if let noise = override["udpNoise"] {
            var udp = (mask["udp"]?.arrayValue ?? []).filter { $0.objectValue?["type"]?.stringValue != "noise" }
            if noise != .null {
                // Noise goes after content masks (salamander) and before socket-level port hopping.
                let hopIdx = udp.firstIndex { $0.objectValue?["type"]?.stringValue == "udphop" } ?? udp.endIndex
                udp.insert(try noiseMask(noise), at: hopIdx)
            }
            mask["udp"] = udp.isEmpty ? nil : .array(udp)
        }

        if mask.isEmpty {
            stream.removeValue(forKey: "finalmask")
        } else {
            stream["finalmask"] = .object(mask)
        }
        out["streamSettings"] = .object(stream)
        outbounds[idx] = .object(out)
        config["outbounds"] = .array(outbounds)
    }

    /// Merges a new override into the stored one (later keys win) for persistence.
    public static func mergedOverride(stored: JSONValue?, update: [String: JSONValue]) -> [String: JSONValue] {
        var merged = stored?.objectValue ?? [:]
        for (k, v) in update { merged[k] = v }
        return merged
    }

    private static func fragmentMask(_ value: JSONValue) throws -> JSONValue {
        guard let o = value.objectValue,
              let packets = o["packets"]?.stringValue,
              let length = o["length"]?.stringValue,
              let interval = o["interval"]?.stringValue else {
            throw ServerCoreError.message("tlsFragment needs string fields packets, length, interval")
        }
        return try XrayConfigBuilder.parseFragmentQueryParam("\(packets),\(length),\(interval)")
    }

    private static func noiseMask(_ value: JSONValue) throws -> JSONValue {
        guard let o = value.objectValue,
              let rand = o["rand"]?.stringValue,
              let delay = o["delay"]?.stringValue else {
            throw ServerCoreError.message("udpNoise needs string fields rand, delay")
        }
        return try XrayConfigBuilder.buildUDPNoiseMask(randRange: rand, delayRange: delay, reset: 0)
    }
}
