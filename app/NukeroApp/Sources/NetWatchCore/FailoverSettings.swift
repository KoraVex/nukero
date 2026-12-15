import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Persistent autofailover setting (`failover.json`) and sanitized `failover_state.json` reader/writer.
/// Serves as the single owner for both
/// `nukero-netwatch` and `nukero-cli`.
public enum FailoverSettings {
    /// Missing or unreadable `failover.json` defaults to enabled.
    public static let defaultEnabled = true
    /// Missing `failback` key defaults to automatic (conservative) failback.
    public static let defaultFailback = true

    /// Maximum accepted size of `failover_state.json` (16 KiB).
    public static let stateMaxBytes = 16 * 1024

    public static let validPhases: Set<String> = [
        "idle", "healthy", "degraded", "repairing", "switching", "cooldown",
    ]

    public static let validSwitchReasons: Set<String> = ["failover", "failback"]

    public static let stateIntKeys: [String] = [
        "updatedAt", "lastProbeAt", "latencyMs", "consecutiveFailures", "cooldownUntil", "nextFailbackAt",
    ]

    public static let stateStringKeys: [String] = [
        "activeServerId", "preferredServerId", "message",
    ]

    /// Read owner's autofailover toggle from `failover.json`; defaults to `true` when missing/malformed.
    public static func readEnabled(paths: NukeroPaths = .system, settingsPath: String? = nil) -> Bool {
        readFlag("enabled", default: defaultEnabled, path: settingsPath ?? paths.failoverSettingsPath)
    }

    /// Read owner's automatic failback toggle from `failover.json`; defaults to `true` when missing/malformed.
    public static func readFailback(paths: NukeroPaths = .system, settingsPath: String? = nil) -> Bool {
        readFlag("failback", default: defaultFailback, path: settingsPath ?? paths.failoverSettingsPath)
    }

    /// Atomically persist the autofailover toggle in `failover.json` (`0644 root:wheel`), keeping `failback`.
    public static func writeEnabled(_ enabled: Bool, paths: NukeroPaths = .system, settingsPath: String? = nil) throws {
        let target = settingsPath ?? paths.failoverSettingsPath
        try write(enabled: enabled, failback: readFailback(settingsPath: target), to: target)
    }

    /// Atomically persist the automatic failback toggle in `failover.json`, keeping `enabled`.
    public static func writeFailback(_ failback: Bool, paths: NukeroPaths = .system, settingsPath: String? = nil) throws {
        let target = settingsPath ?? paths.failoverSettingsPath
        try write(enabled: readEnabled(settingsPath: target), failback: failback, to: target)
    }

    /// `generation` of `failover.json`: bumped by every write so automatic switches can tell that the
    /// owner changed the settings (even off and on again) while they were deciding. Missing = 0.
    public static func readGeneration(paths: NukeroPaths = .system, settingsPath: String? = nil) -> Int {
        ActivationExpectation.readSettingsGeneration(path: settingsPath ?? paths.failoverSettingsPath)
    }

    private static func write(enabled: Bool, failback: Bool, to target: String) throws {
        let generation = ActivationExpectation.readSettingsGeneration(path: target) + 1
        let payload = "{\"enabled\": \(enabled ? "true" : "false"), \"failback\": \(failback ? "true" : "false"), \"generation\": \(generation)}\n"
        try AtomicFile.writeText(payload, to: target, mode: 0o644)
    }

    private static func readFlag(_ key: String, default fallback: Bool, path: String) -> Bool {
        guard let data = FileManager.default.contents(atPath: path),
              let parsed = try? JSONValue.parse(data: data),
              let obj = parsed.objectValue,
              case .bool(let flag)? = obj[key] else {
            return fallback
        }
        return flag
    }

    /// Atomically publish `failover_state.json` (`0644 root:wheel`).
    public static func publishState(_ data: Data, paths: NukeroPaths = .system, statePath: String? = nil) throws {
        let target = statePath ?? paths.failoverStatePath
        try AtomicFile.write(data, to: target, mode: 0o644)
    }

    /// Read and sanitize `failover_state.json` published by `nukero-netwatch`, preserving explicit `null`s
    /// for every known key so the JSON output matches Python `read_failover_state()` exactly.
    public static func readStateJSON(paths: NukeroPaths = .system, statePath: String? = nil) -> JSONValue? {
        let target = statePath ?? paths.failoverStatePath
        let fd = open(target, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        let cap = stateMaxBytes + 1
        while raw.count < cap {
            let toRead = min(buf.count, cap - raw.count)
            let n = buf.withUnsafeMutableBytes { ptr -> Int in
                guard let base = ptr.baseAddress else { return 0 }
                return Darwin.read(fd, base, toRead)
            }
            if n > 0 {
                raw.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                return nil
            }
        }
        guard raw.count <= stateMaxBytes else { return nil }
        guard String(data: raw, encoding: .utf8) != nil,
              let parsed = try? JSONValue.parse(data: raw),
              let dataObj = parsed.objectValue else {
            return nil
        }

        let phase: String
        if case .string(let rawPhase)? = dataObj["phase"], validPhases.contains(rawPhase) {
            phase = rawPhase
        } else {
            phase = "idle"
        }

        var state: [String: JSONValue] = ["phase": .string(phase)]

        for key in stateIntKeys {
            if case .int(let intVal)? = dataObj[key] {
                state[key] = .int(intVal)
            } else {
                state[key] = .null
            }
        }

        for key in stateStringKeys {
            if case .string(let strVal)? = dataObj[key] {
                state[key] = .string(String(strVal.prefix(256)))
            } else {
                state[key] = .null
            }
        }

        if case .bool(let probeOk)? = dataObj["lastProbeOk"] {
            state["lastProbeOk"] = .bool(probeOk)
        } else {
            state["lastProbeOk"] = .null
        }

        state["lastSwitch"] = sanitizeSwitch(dataObj["lastSwitch"]) ?? .null
        return .object(state)
    }

    private static func sanitizeSwitch(_ raw: JSONValue?) -> JSONValue? {
        guard case .object(let obj)? = raw,
              case .string(let reason)? = obj["reason"],
              validSwitchReasons.contains(reason),
              case .int(let at)? = obj["at"] else {
            return nil
        }
        var out: [String: JSONValue] = [
            "reason": .string(reason),
            "at": .int(at),
        ]
        for key in ["fromServerId", "toServerId"] {
            if case .string(let val)? = obj[key], val.count <= 128 {
                out[key] = .string(val)
            } else {
                out[key] = .null
            }
        }
        return .object(out)
    }

    /// Build the `failover` block for `nukero failover status --json` and `nukero status --json`.
    public static func statusBlock(
        paths: NukeroPaths = .system,
        settingsPath: String? = nil,
        statePath: String? = nil
    ) -> JSONValue {
        let enabled = readEnabled(paths: paths, settingsPath: settingsPath)
        let failback = readFailback(paths: paths, settingsPath: settingsPath)
        let state = readStateJSON(paths: paths, statePath: statePath)
        return .object([
            "enabled": .bool(enabled),
            "failback": .bool(failback),
            "state": state ?? .null,
        ])
    }
}
