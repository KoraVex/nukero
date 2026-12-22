import BypassProbeCore
import CoreRuntime
import Darwin
import Foundation
import StateCore
import SysNetCore
import NukeroSchema

/// GID 888 LAN allowlist validation, atomic persistence (`lan_allow.json` + `gid888_lan_allow.txt`),
/// default gateway detection, PF table synchronization, and rollback-safe `lan apply`.
public enum LanAllowStore {
    public enum ValidationError: Error, Equatable, CustomStringConvertible {
        case message(String)

        public var description: String {
            if case .message(let text) = self { return text }
            return "Invalid LAN allowlist"
        }
    }

    /// Validate that `rawIP` is a single RFC1918 IPv4 address (no CIDR, whitespace, loopback, or domains).
    public static func validateRFC1918HostIP(_ rawIP: String) throws -> String {
        let text = rawIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty || text.contains("/") || text.rangeOfCharacter(from: .whitespacesAndNewlines) != nil {
            throw ValidationError.message("Invalid IPv4 host address (CIDR/whitespace forbidden): '\(rawIP)'")
        }
        guard let canonical = canonicalIPv4(text) else {
            throw ValidationError.message("Invalid IPv4 address: '\(text)'")
        }
        guard LanAllowValidator.isValidRFC1918HostIP(canonical) else {
            throw ValidationError.message("IP address \(text) is outside RFC1918 private ranges (10/8, 172.16/12, 192.168/16)")
        }
        return canonical
    }

    /// Strictly validate a `lan_allow` JSON payload (`{enabled: bool, hosts: [{ip, label?}]}`).
    public static func validatePayload(_ payload: JSONValue) throws -> LanAllowApplyPayload {
        guard case .object(let obj) = payload else {
            throw ValidationError.message("LAN allowlist payload must be a JSON object")
        }
        guard case .bool(let enabled)? = obj["enabled"] else {
            throw ValidationError.message("'enabled' must be a strict boolean (true/false)")
        }
        guard case .array(let rawHosts)? = obj["hosts"] else {
            throw ValidationError.message("'hosts' must be a JSON array")
        }
        if rawHosts.count > NukeroConstants.lanAllowMaxHosts {
            throw ValidationError.message("Too many LAN hosts (max \(NukeroConstants.lanAllowMaxHosts))")
        }

        var normalized: [LanHostEntry] = []
        var seenIPs = Set<String>()

        for (idx, item) in rawHosts.enumerated() {
            guard case .object(let itemObj) = item else {
                throw ValidationError.message("hosts[\(idx)] must be an object")
            }
            guard case .string(let rawIP)? = itemObj["ip"] else {
                throw ValidationError.message("Host IP must be a string")
            }
            let ipStr = try validateRFC1918HostIP(rawIP)
            if seenIPs.contains(ipStr) {
                throw ValidationError.message("Duplicate LAN host IP: \(ipStr)")
            }
            seenIPs.insert(ipStr)

            let rawLabel: String
            switch itemObj["label"] {
            case nil, .null:
                rawLabel = ""
            case .string(let str):
                rawLabel = str
            default:
                throw ValidationError.message("hosts[\(idx)].label must be a string")
            }

            if rawLabel.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) {
                throw ValidationError.message("hosts[\(idx)].label must not contain control characters or newlines")
            }
            let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            if label.count > 64 {
                throw ValidationError.message("hosts[\(idx)].label exceeds 64 characters")
            }
            normalized.append(LanHostEntry(ip: ipStr, label: label))
        }

        return LanAllowApplyPayload(enabled: enabled, hosts: normalized)
    }

    /// Read and validate `lan_allow.json`; fail-closed to disabled empty list on missing/corrupt file.
    public static func readConfig(paths: NukeroPaths = .system, jsonPath: String? = nil) -> LanAllowApplyPayload {
        let target = jsonPath ?? paths.lanAllowJsonPath
        guard let data = FileManager.default.contents(atPath: target),
              let parsed = try? JSONValue.parse(data: data),
              let validated = try? validatePayload(parsed) else {
            return LanAllowApplyPayload(enabled: false, hosts: [])
        }
        return validated
    }

    /// Atomically persist `lan_allow.json` and runtime `gid888_lan_allow.txt` (`0644 root:wheel`).
    public static func writeFiles(
        _ config: LanAllowApplyPayload,
        paths: NukeroPaths = .system,
        jsonPath: String? = nil,
        txtPath: String? = nil
    ) throws {
        // Re-validate defensively before writing.
        let jsonValue = JSONValue.object([
            "enabled": .bool(config.enabled),
            "hosts": .array(config.hosts.map { .object(["ip": .string($0.ip), "label": .string($0.label)]) }),
        ])
        let validated = try validatePayload(jsonValue)
        let validatedJSON = JSONValue.object([
            "enabled": .bool(validated.enabled),
            "hosts": .array(validated.hosts.map { .object(["ip": .string($0.ip), "label": .string($0.label)]) }),
        ])
        let jsonData = try validatedJSON.encodeData(pretty: true, sortedKeys: false)
        var jsonText = String(decoding: jsonData, as: UTF8.self)
        if !jsonText.hasSuffix("\n") {
            jsonText.append("\n")
        }

        let txtText: String
        if validated.enabled && !validated.hosts.isEmpty {
            txtText = validated.hosts.map(\.ip).joined(separator: "\n") + "\n"
        } else {
            txtText = ""
        }

        try AtomicFile.writeText(jsonText, to: jsonPath ?? paths.lanAllowJsonPath, mode: 0o644)
        try AtomicFile.writeText(txtText, to: txtPath ?? paths.lanAllowTxtPath, mode: 0o644)
    }

    /// Detect router/gateway IPv4 on the physical egress interface (never `utun99`).
    public static func getDefaultGatewayIP(
        iface explicitIface: String? = nil,
        runner: CommandRunner = BoundedProcess()
    ) -> String? {
        guard let iface = explicitIface ?? PhysicalInterface.detectDefaultInterface(runner: runner) else {
            return nil
        }
        let resOpt = runner.run("/usr/sbin/ipconfig", ["getoption", iface, "router"], timeout: 2.0)
        if resOpt.succeeded {
            let cand = resOpt.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if let ip = canonicalIPv4(cand) {
                return ip
            }
        }
        let resNetstat = runner.run("/usr/sbin/netstat", ["-rn", "-f", "inet"], timeout: 3.0)
        if resNetstat.succeeded {
            for line in resNetstat.stdout.components(separatedBy: .newlines) {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count >= 4 && parts[0] == "default" && String(parts[3]) == iface {
                    if let ip = canonicalIPv4(String(parts[1])) {
                        return ip
                    }
                }
            }
        }
        return nil
    }

    /// Read deduplicated IPv4 addresses currently loaded in PF table `<gid888_lan_allow>`.
    public static func getPfLanTableIPs(runner: CommandRunner = BoundedProcess(), timeout: TimeInterval = 5.0) -> [String] {
        let res = runner.run(PFControl.pfctl, ["-a", "nukero", "-t", PFControl.lanAllowTable, "-T", "show"], timeout: timeout)
        guard res.succeeded else { return [] }
        var ips: [String] = []
        for rawLine in res.stdout.components(separatedBy: .newlines) {
            let cand = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !cand.isEmpty, let ip = canonicalIPv4(cand) else { continue }
            if !ips.contains(ip) {
                ips.append(ip)
            }
        }
        return ips
    }

    /// Synchronize PF table `<gid888_lan_allow>` with `txtPath` and kill states for removed IPs.
    public static func syncPfLanTable(
        paths: NukeroPaths = .system,
        txtPath: String? = nil,
        killRemoved: Bool = true,
        runner: CommandRunner = BoundedProcess(),
        timeout: TimeInterval = 10.0
    ) -> (ok: Bool, message: String) {
        let targetTxt = txtPath ?? paths.lanAllowTxtPath
        let prevIPs = getPfLanTableIPs(runner: runner, timeout: timeout)
        var targetIPs: [String] = []

        if FileManager.default.fileExists(atPath: targetTxt) {
            guard let text = try? String(contentsOfFile: targetTxt, encoding: .utf8) else {
                return (false, "Failed reading \(targetTxt)")
            }
            for rawLine in text.components(separatedBy: .newlines) {
                let cand = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cand.isEmpty {
                    targetIPs.append(cand)
                }
            }
        }

        let args: [String]
        if !targetIPs.isEmpty {
            args = ["-a", "nukero", "-t", PFControl.lanAllowTable, "-T", "replace", "-f", targetTxt]
        } else {
            args = ["-a", "nukero", "-t", PFControl.lanAllowTable, "-T", "flush"]
        }

        let res = runner.run(PFControl.pfctl, args, timeout: timeout)
        if !res.succeeded {
            let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ? "pfctl exited with \(res.status)"
                    : res.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
                : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            return (false, err)
        }

        if killRemoved {
            let targetSet = Set(targetIPs)
            for oldIP in prevIPs where !targetSet.contains(oldIP) {
                _ = runner.run(PFControl.pfctl, ["-k", "0.0.0.0/0", "-k", oldIP], timeout: 3.0)
            }
        }

        return (true, "ok")
    }

    /// Build `nukero lan status --json` payload (preserving explicit `null` for `default_gateway`).
    public static func status(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> LanAllowStatus {
        let cfg = readConfig(paths: paths)
        let anchorLoaded = (runner is BoundedProcess)
            ? PFControl.isAnchorLoaded(runner: runner)
            : PFControl.getStatus(paths: paths, runner: runner).anchorLoaded
        let isCaptive = PauseStateStore.readPauseUntil(paths: paths) != nil
        let activeIPs = (anchorLoaded && !isCaptive) ? getPfLanTableIPs(runner: runner) : []
        return LanAllowStatus(
            enabled: cfg.enabled,
            hosts: cfg.hosts,
            activePfIps: activeIPs,
            defaultGateway: getDefaultGatewayIP(runner: runner)
        )
    }

    /// Convert `LanAllowStatus` to `JSONValue` with explicit `null` for `default_gateway`.
    public static func statusJSON(_ status: LanAllowStatus) -> JSONValue {
        .object([
            "enabled": .bool(status.enabled),
            "hosts": .array(status.hosts.map { .object(["ip": .string($0.ip), "label": .string($0.label)]) }),
            "activePfIps": .array(status.activePfIps.map(JSONValue.string)),
            "default_gateway": status.defaultGateway.map(JSONValue.string) ?? .null,
        ])
    }

    /// Apply a validated LAN allowlist under `StateLock` with atomic file + PF table rollback.
    public static func apply(
        _ newCfg: LanAllowApplyPayload,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) throws -> LanAllowApplyResponse {
        try StateLock.withLock(paths: paths) {
            try applyLocked(newCfg, paths: paths, runner: runner)
        }
    }

    /// Locked core of `lan apply` (callable directly in unit tests with custom paths/runner).
    public static func applyLocked(
        _ newCfg: LanAllowApplyPayload,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) throws -> LanAllowApplyResponse {
        let fm = FileManager.default
        let prevJsonData = fm.contents(atPath: paths.lanAllowJsonPath)
        let prevTxtData = fm.contents(atPath: paths.lanAllowTxtPath)

        do {
            try writeFiles(newCfg, paths: paths)
        } catch {
            throw ValidationError.message("Failed writing LAN allowlist files: \(error)")
        }

        let anchorLoaded = (runner is BoundedProcess)
            ? PFControl.isAnchorLoaded(runner: runner)
            : PFControl.getStatus(paths: paths, runner: runner).anchorLoaded
        let isCaptive = PauseStateStore.readPauseUntil(paths: paths) != nil
        if anchorLoaded && !isCaptive {
            let (ok, errMsg) = syncPfLanTable(paths: paths, killRemoved: true, runner: runner)
            if !ok {
                // Rollback files and PF table on failure
                if let prevJsonData {
                    try? AtomicFile.write(prevJsonData, to: paths.lanAllowJsonPath, mode: 0o644)
                } else {
                    try? fm.removeItem(atPath: paths.lanAllowJsonPath)
                }
                if let prevTxtData {
                    try? AtomicFile.write(prevTxtData, to: paths.lanAllowTxtPath, mode: 0o644)
                } else {
                    try? fm.removeItem(atPath: paths.lanAllowTxtPath)
                }
                _ = syncPfLanTable(paths: paths, killRemoved: false, runner: runner)
                throw ValidationError.message("PF table update failed; rolled back: \(errMsg)")
            }
        }

        let activeIPs = (anchorLoaded && !isCaptive) ? getPfLanTableIPs(runner: runner) : []
        return LanAllowApplyResponse(
            status: "ok",
            enabled: newCfg.enabled,
            hosts: newCfg.hosts,
            activePfIps: activeIPs
        )
    }

    static func canonicalIPv4(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var octets: [UInt8] = []
        octets.reserveCapacity(4)
        for p in parts {
            guard !p.isEmpty, p.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
            if p.count > 1 && p.first == "0" { return nil }
            guard let v = UInt8(p) else { return nil }
            octets.append(v)
        }
        return "\(octets[0]).\(octets[1]).\(octets[2]).\(octets[3])"
    }
}
