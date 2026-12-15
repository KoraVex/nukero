import CoreRuntime
import Foundation
import NukeroSchema

/// Xray daemon config normalization (loopback SOCKS UDP inbound, XHTTP xmux floor),
/// 2-hop relay chaining (`dialerProxy: "relay-entry"`), and `nukero-xray run -test` validation.
public enum XrayConfigBuilder {
    public static let relayEntryTag = "relay-entry"
    public static let xhttpXmuxMinConnections = NukeroConstants.xhttpXmuxMinConnections
    private static let xhttpNetworks: Set<String> = ["xhttp", "splithttp"]

    public static let socksInboundSettings: [String: JSONValue] = [
        "auth": .string("noauth"),
        "udp": .bool(true),
        "ip": .string(NukeroConstants.loopbackHost),
    ]

    /// Canonical loopback-only Xray inbounds (127.0.0.1:18088 SOCKS5 UDP + 127.0.0.1:18089 HTTP).
    public static func canonicalInbounds() -> [JSONValue] {
        [
            .object([
                "tag": .string("socks-in"),
                "port": .int(Int64(NukeroConstants.socksPort)),
                "listen": .string(NukeroConstants.loopbackHost),
                "protocol": .string("socks"),
                "settings": .object(socksInboundSettings),
            ]),
            .object([
                "tag": .string("http-in"),
                "port": .int(Int64(NukeroConstants.httpProxyPort)),
                "listen": .string(NukeroConstants.loopbackHost),
                "protocol": .string("http"),
                "settings": .object(["allowTransparent": .bool(false)]),
            ]),
        ]
    }

    public static func canonicalBlockOutbound() -> JSONValue {
        .object([
            "tag": .string("block"),
            "protocol": .string("blackhole"),
            "settings": .object([
                "response": .object(["type": .string("none")]),
            ]),
        ])
    }

    public static func canonicalRouting() -> JSONValue {
        .object([
            "domainStrategy": .string("AsIs"),
            "rules": .array([
                .object([
                    "type": .string("field"),
                    "inboundTag": .array([.string("socks-in"), .string("http-in")]),
                    "outboundTag": .string("proxy"),
                ]),
            ]),
        ])
    }

    public static func canonicalLogConfig() -> JSONValue {
        .object([
            "access": .string("none"),
            "loglevel": .string("warning"),
        ])
    }

    /// Force the loopback SOCKS inbound (`socks-in`) to canonical UDP-capable settings. Returns true if changed.
    @discardableResult
    public static func normalizeSocksInbound(_ config: inout [String: JSONValue]) -> Bool {
        guard var inbounds = config["inbounds"]?.arrayValue else { return false }
        var changed = false
        for i in inbounds.indices {
            guard var inbound = inbounds[i].objectValue,
                  inbound["protocol"]?.stringValue == "socks" else { continue }
            var settings: [String: JSONValue]
            if let existing = inbound["settings"]?.objectValue {
                settings = existing
            } else {
                settings = [:]
                changed = true
            }
            for (k, v) in socksInboundSettings {
                if settings[k] != v {
                    settings[k] = v
                    changed = true
                }
            }
            if changed {
                inbound["settings"] = .object(settings)
                inbounds[i] = .object(inbound)
            }
        }
        if changed {
            config["inbounds"] = .array(inbounds)
        }
        return changed
    }

    /// Upper bound of an Xray Int32Range (`int`, `"N"`, or `"N-M"`); nil if unparsable.
    public static func xmuxUpperBound(_ value: JSONValue?) -> Int? {
        guard let value else { return nil }
        switch value {
        case .bool:
            return nil
        case .int(let i):
            return Int(i)
        case .string(let s):
            let parts = s.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-", omittingEmptySubsequences: false)
            guard (1...2).contains(parts.count) else { return nil }
            var nums: [Int] = []
            for p in parts {
                let trimmed = p.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, trimmed.allSatisfy({ $0.isASCII && $0.isNumber }), let n = Int(trimmed) else {
                    return nil
                }
                nums.append(n)
            }
            return nums.max()
        default:
            return nil
        }
    }

    @discardableResult
    private static func normalizeXhttpSettingsXmux(_ xhttpSettings: inout [String: JSONValue]) -> Bool {
        guard var extra = xhttpSettings["extra"]?.objectValue else { return false }
        var changed = false
        if var xmux = extra["xmux"]?.objectValue, xmux["maxConnections"] != nil {
            let ceiling = xmuxUpperBound(xmux["maxConnections"])
            let concurrency = xmuxUpperBound(xmux["maxConcurrency"] ?? .int(0)) ?? 0
            if let ceiling, ceiling > 0, ceiling < xhttpXmuxMinConnections, concurrency == 0 {
                xmux["maxConnections"] = .int(Int64(xhttpXmuxMinConnections))
                extra["xmux"] = .object(xmux)
                changed = true
            }
        }
        if var download = extra["downloadSettings"]?.objectValue,
           var dlXhttp = download["xhttpSettings"]?.objectValue {
            if normalizeXhttpSettingsXmux(&dlXhttp) {
                download["xhttpSettings"] = .object(dlXhttp)
                extra["downloadSettings"] = .object(download)
                changed = true
            }
        }
        if changed {
            xhttpSettings["extra"] = .object(extra)
        }
        return changed
    }

    /// Raise an explicit XHTTP `xmux.maxConnections` below `xhttpXmuxMinConnections`. Returns true if changed.
    @discardableResult
    public static func normalizeXhttpXmux(_ config: inout [String: JSONValue]) -> Bool {
        guard var outbounds = config["outbounds"]?.arrayValue else { return false }
        var changed = false
        for i in outbounds.indices {
            guard var outbound = outbounds[i].objectValue,
                  var stream = outbound["streamSettings"]?.objectValue,
                  let net = stream["network"]?.stringValue,
                  xhttpNetworks.contains(net) else { continue }
            if var settings = stream["xhttpSettings"]?.objectValue {
                if normalizeXhttpSettingsXmux(&settings) {
                    stream["xhttpSettings"] = .object(settings)
                    outbound["streamSettings"] = .object(stream)
                    outbounds[i] = .object(outbound)
                    changed = true
                }
            } else if var settings = stream["splithttpSettings"]?.objectValue {
                if normalizeXhttpSettingsXmux(&settings) {
                    stream["splithttpSettings"] = .object(settings)
                    outbound["streamSettings"] = .object(stream)
                    outbounds[i] = .object(outbound)
                    changed = true
                }
            }
        }
        if changed {
            config["outbounds"] = .array(outbounds)
        }
        return changed
    }

    /// Force the canonical `log` object. The daemon runs unprivileged and logs through launchd's
    /// `StandardErrorPath`; any profile-supplied `log.error`/`log.access` file path (legacy or foreign)
    /// would make it fail with `permission denied`. Returns true if changed.
    @discardableResult
    public static func normalizeLog(_ config: inout [String: JSONValue]) -> Bool {
        let canonical = canonicalLogConfig()
        if config["log"] == canonical { return false }
        config["log"] = canonical
        return true
    }

    /// Apply every in-place daemon normalization (canonical log, loopback SOCKS UDP + XHTTP xmux pool). Returns true if changed.
    @discardableResult
    public static func normalizeDaemonConfig(_ config: inout [String: JSONValue]) -> Bool {
        let logChanged = normalizeLog(&config)
        let socksChanged = normalizeSocksInbound(&config)
        let xmuxChanged = normalizeXhttpXmux(&config)
        // Last line of defence: Xray 26 refuses to start with `allowInsecure: true`.
        let tlsChanged = ((try? TLSVerification.normalize(config: &config, strict: false))?.changed) ?? false
        return logChanged || socksChanged || xmuxChanged || tlsChanged
    }

    /// Return a copy of `xrayConfig` normalized for the daemon (canonical `log`, see `normalizeDaemonConfig`).
    /// This exact object must be validated and written; `servers.json` is never touched.
    public static func prepareForDaemon(
        _ config: [String: JSONValue],
        paths: NukeroPaths = .system
    ) -> [String: JSONValue] {
        var copy = config
        normalizeDaemonConfig(&copy)
        return copy
    }

    /// Extract the first non-direct/non-blackhole proxy outbound from an Xray config.
    private static func extractPrimaryProxyOutbound(_ config: [String: JSONValue]) throws -> [String: JSONValue] {
        try primaryProxyOutbound(config)
    }

    /// Index of the first real proxy outbound (not `freedom`/`direct`/`blackhole`, not tagged `direct`/`block`).
    public static func primaryProxyOutboundIndex(_ config: [String: JSONValue]) -> Int? {
        let skipProtos: Set<String> = ["freedom", "direct", "blackhole"]
        let skipTags: Set<String> = ["direct", "block"]
        for (i, item) in (config["outbounds"]?.arrayValue ?? []).enumerated() {
            guard let out = item.objectValue else { continue }
            let proto = (out["protocol"]?.stringValue ?? "").lowercased()
            let tag = (out["tag"]?.stringValue ?? "").lowercased()
            if skipProtos.contains(proto) || skipTags.contains(tag) {
                continue
            }
            return i
        }
        return nil
    }

    public static func primaryProxyOutbound(_ config: [String: JSONValue]) throws -> [String: JSONValue] {
        guard let i = primaryProxyOutboundIndex(config),
              let out = config["outbounds"]?.arrayValue?[i].objectValue else {
            throw ServerCoreError.message("Xray config does not contain a valid proxy outbound")
        }
        return out
    }

    /// Extracts normalized proxy outbound(s) for ephemeral `XrayURLProber` URL-testing:
    /// returns `[singleOutbound]` for direct Xray profiles or `[exitOutbound, relayEntryOutbound]`
    /// for 2-hop `relayServerId` chains. Returns empty if `xrayConfig` is missing/invalid or the
    /// chain cannot run. A chain is taken from `buildChainedConfig`, the exact config the daemon
    /// runs, so the probe sees the same anti-DPI placement (exit mask dropped, TLS Fragment moved
    /// to `relay-entry`) instead of the raw profiles.
    public static func extractProbeOutbounds(
        server: [String: JSONValue],
        egressServer: [String: JSONValue]
    ) -> [[String: JSONValue]] {
        guard var exitCfg = server["xrayConfig"]?.objectValue else { return [] }
        if egressServer["id"]?.stringValue != server["id"]?.stringValue,
           let relayCfg = egressServer["xrayConfig"]?.objectValue {
            guard let chained = try? buildChainedConfig(exitConfig: exitCfg, relayConfig: relayCfg),
                  let outs = chained["outbounds"]?.arrayValue?.compactMap({ $0.objectValue }),
                  let exitOut = outs.first(where: { $0["tag"]?.stringValue != relayEntryTag }),
                  let relayOut = outs.first(where: { $0["tag"]?.stringValue == relayEntryTag }) else {
                return []
            }
            return [exitOut, relayOut]
        }
        normalizeXhttpXmux(&exitCfg)
        guard let exitOut = try? extractPrimaryProxyOutbound(exitCfg) else { return [] }
        return [exitOut]
    }

    /// Parses a share-link `fragment=<packets>,<length>,<interval>` parameter into an Xray 26.11.9
    /// `streamSettings.finalmask.tcp` fragment mask (ADR 0008, no `freedom` outbound).
    public static func parseFragmentQueryParam(_ raw: String) throws -> JSONValue {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false).map {
            $0.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard parts.count == 3 else {
            throw ServerCoreError.message("Invalid fragment parameter (expected 'packets,length,interval', e.g. 'tlshello,100-200,10-20')")
        }
        let packets = parts[0]
        let length = parts[1]
        let interval = parts[2]
        guard packets == "tlshello" || isValidIntRange(packets, minVal: 1, maxVal: 65535) else {
            throw ServerCoreError.message("Invalid fragment packets '\(packets)' (expected 'tlshello' or integer range)")
        }
        guard isValidIntRange(length, minVal: 1, maxVal: 4096) else {
            throw ServerCoreError.message("Invalid fragment length '\(length)' (expected 1..4096 or 'min-max')")
        }
        guard isValidIntRange(interval, minVal: 0, maxVal: 10_000) else {
            throw ServerCoreError.message("Invalid fragment interval '\(interval)' (expected 0..10000 ms or 'min-max')")
        }
        return .object([
            "type": .string("fragment"),
            "settings": .object([
                "packets": .string(packets),
                "length": .string(length),
                "interval": .string(interval),
            ]),
        ])
    }

    /// Builds a validated Xray 26.11.9 `streamSettings.finalmask.udp` noise mask (ADR 0008).
    public static func buildUDPNoiseMask(randRange: String = "10-20", delayRange: String = "10-16", reset: Int = 0) throws -> JSONValue {
        guard isValidIntRange(randRange, minVal: 1, maxVal: 1200) else {
            throw ServerCoreError.message("Invalid UDP noise rand range '\(randRange)'")
        }
        guard isValidIntRange(delayRange, minVal: 0, maxVal: 5000) else {
            throw ServerCoreError.message("Invalid UDP noise delay range '\(delayRange)'")
        }
        guard (0...3600).contains(reset) else {
            throw ServerCoreError.message("Invalid UDP noise reset '\(reset)'")
        }
        return .object([
            "type": .string("noise"),
            "settings": .object([
                "reset": .int(Int64(reset)),
                "noise": .array([
                    .object([
                        "rand": .string(randRange),
                        "delay": .string(delayRange),
                    ]),
                ]),
            ]),
        ])
    }

    private static func isValidIntRange(_ raw: String, minVal: Int, maxVal: Int) -> Bool {
        let parts = raw.split(separator: "-", omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return false }
        var vals: [Int] = []
        for p in parts {
            let s = String(p)
            guard !s.isEmpty, s.allSatisfy(\.isNumber), let n = Int(s), (minVal...maxVal).contains(n) else {
                return false
            }
            vals.append(n)
        }
        if vals.count == 2 { return vals[0] <= vals[1] }
        return true
    }

    /// Compose a 2-hop Xray config where `exitConfig`'s proxy outbound dials through `relayConfig` (`dialerProxy: "relay-entry"`).
    public static func buildChainedConfig(
        exitConfig: [String: JSONValue],
        relayConfig: [String: JSONValue]
    ) throws -> [String: JSONValue] {
        var exitOut = try extractPrimaryProxyOutbound(exitConfig)
        var relayOut = try extractPrimaryProxyOutbound(relayConfig)

        if (exitOut["protocol"]?.stringValue ?? "").lowercased() == "hysteria" {
            throw ServerCoreError.message("Hysteria 2 is not supported as a 2-hop exit behind a TCP relay")
        }

        exitOut.removeValue(forKey: "sendThrough")
        relayOut.removeValue(forKey: "sendThrough")

        if var relayStream = relayOut["streamSettings"]?.objectValue,
           var relaySockopt = relayStream["sockopt"]?.objectValue {
            relaySockopt.removeValue(forKey: "dialerProxy")
            relayStream["sockopt"] = .object(relaySockopt)
            relayOut["streamSettings"] = .object(relayStream)
        }
        relayOut["tag"] = .string(relayEntryTag)

        let exitTag = exitOut["tag"]?.stringValue ?? ""
        if exitTag.isEmpty || exitTag.lowercased() == relayEntryTag {
            exitOut["tag"] = .string("proxy")
        }

        var exitStream = exitOut["streamSettings"]?.objectValue ?? [:]
        // Anti-DPI masks only matter on the hop the censor sees (ADR 0008): the exit's handshake
        // travels inside the relay tunnel, so its finalmask is dropped. If the relay has no masks
        // of its own, the exit's TLS Fragment is carried over to `relay-entry` (user intent kept).
        if let exitMask = exitStream.removeValue(forKey: "finalmask")?.objectValue,
           let exitTCP = exitMask["tcp"],
           (relayOut["protocol"]?.stringValue ?? "").lowercased() != "hysteria",
           var relayStream = relayOut["streamSettings"]?.objectValue,
           relayStream["finalmask"] == nil {
            relayStream["finalmask"] = .object(["tcp": exitTCP])
            relayOut["streamSettings"] = .object(relayStream)
        }
        var exitSockopt = exitStream["sockopt"]?.objectValue ?? [:]
        exitSockopt["dialerProxy"] = .string(relayEntryTag)
        exitStream["sockopt"] = .object(exitSockopt)
        exitOut["streamSettings"] = .object(exitStream)

        var chained = exitConfig
        chained["outbounds"] = .array([.object(exitOut), .object(relayOut)])
        normalizeDaemonConfig(&chained)
        return chained
    }

    /// Validate an Xray JSON configuration using `nukero-xray run -test` in a private 0700 directory.
    public static func validateConfig(
        _ config: [String: JSONValue],
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> (ok: Bool, message: String) {
        let xrayBin = FileManager.default.isExecutableFile(atPath: paths.xrayBin)
            ? paths.xrayBin
            : "/usr/local/bin/xray"

        // Same function the daemon write uses, so the validated object equals the written one.
        var testData = config
        normalizeLog(&testData)

        guard let encoded = try? JSONValue.object(testData).encodeData(pretty: true, sortedKeys: false) else {
            return (false, "Failed to encode Xray config for validation")
        }

        let handle: PrivateValidationDir.Handle
        do {
            handle = try PrivateValidationDir.create(prefix: "xray_val_", data: encoded, paths: paths)
        } catch {
            return (false, "Failed to create private validation directory: \(error)")
        }
        defer { handle.cleanup() }

        let res = runner.run(xrayBin, ["run", "-test", "-c", handle.filePath], timeout: 10.0)
        if res.succeeded {
            return (true, "Configuration OK.")
        }
        if res.timedOut {
            return (false, "nukero-xray run -test timed out")
        }
        let stderr = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let stdout = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = stderr.isEmpty ? stdout : stderr
        if detail.contains("panic:") || detail.contains("runtime error:") {
            return (false, "Xray rejected configuration (invalid parameters)")
        }
        return (false, detail.isEmpty ? "Xray validation exited \(res.status)" : detail)
    }

    /// Root-only `nukero internal normalize-xray`: normalizes preserved `xray.json` in place if needed
    /// and validates via `nukero-xray run -test`. Returns `"unchanged"` or `"migrated"`.
    public static func normalizeInstalledXrayFile(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) throws -> String {
        let data = try Data(contentsOf: URL(fileURLWithPath: paths.xrayConfPath))
        guard var cfg = try JSONValue.parse(data: data).objectValue else {
            throw ServerCoreError.message("xray.json is not a JSON object")
        }
        if !normalizeDaemonConfig(&cfg) {
            return "unchanged"
        }
        let (ok, err) = validateConfig(cfg, paths: paths, runner: runner)
        if !ok {
            let lastLine = err.split(whereSeparator: \.isNewline).last.map(String.init) ?? "invalid"
            throw ServerCoreError.message("invalid: \(lastLine)")
        }
        let encoded = try JSONValue.object(cfg).encodeData(pretty: true, sortedKeys: false)
        try AtomicFile.write(encoded, to: paths.xrayConfPath, mode: 0o640, groupName: "nukero-proxy")
        return "migrated"
    }
}
