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

    /// Maximum number of server ids kept in `order` / `excluded`.
    public static let backupsMaxIds = 256
    /// Maximum length of one server id in `order` / `excluded`.
    public static let backupsMaxIdLength = 128

    /// Owner's priority of backup servers for automatic failover (`order` in `failover.json`).
    /// `nil` (missing, `null` or malformed) means automatic order. Tolerant: non-string, empty,
    /// over-long and duplicate items are dropped, at most `backupsMaxIds` ids are kept.
    public static func readOrder(paths: NukeroPaths = .system, settingsPath: String? = nil) -> [String]? {
        guard let obj = readObject(path: settingsPath ?? paths.failoverSettingsPath),
              case .array(let items)? = obj["order"] else {
            return nil
        }
        return sanitizeIds(items)
    }

    /// Servers the owner never wants chosen automatically (`excluded` in `failover.json`); missing = `[]`.
    public static func readExcluded(paths: NukeroPaths = .system, settingsPath: String? = nil) -> [String] {
        guard let obj = readObject(path: settingsPath ?? paths.failoverSettingsPath),
              case .array(let items)? = obj["excluded"] else {
            return []
        }
        return sanitizeIds(items)
    }

    /// Atomically persist the autofailover toggle in `failover.json` (`0644 root:wheel`), keeping the other fields.
    public static func writeEnabled(_ enabled: Bool, paths: NukeroPaths = .system, settingsPath: String? = nil) throws {
        let target = settingsPath ?? paths.failoverSettingsPath
        var settings = readSettings(target)
        settings.enabled = enabled
        try write(settings, to: target)
    }

    /// Atomically persist the automatic failback toggle in `failover.json`, keeping the other fields.
    public static func writeFailback(_ failback: Bool, paths: NukeroPaths = .system, settingsPath: String? = nil) throws {
        let target = settingsPath ?? paths.failoverSettingsPath
        var settings = readSettings(target)
        settings.failback = failback
        try write(settings, to: target)
    }

    /// Atomically persist the owner's backup order (`nil` = automatic) and exclusions, keeping
    /// `enabled`/`failback` and bumping `generation`. Ids are sanitized like the readers do.
    public static func writeBackups(order: [String]?, excluded: [String], paths: NukeroPaths = .system,
                                    settingsPath: String? = nil) throws {
        let target = settingsPath ?? paths.failoverSettingsPath
        var settings = readSettings(target)
        settings.order = order.map { sanitizeIds($0.map(JSONValue.string)) }
        settings.excluded = sanitizeIds(excluded.map(JSONValue.string))
        try write(settings, to: target)
    }

    /// `generation` of `failover.json`: bumped by every write so automatic switches can tell that the
    /// owner changed the settings (even off and on again) while they were deciding. Missing = 0.
    public static func readGeneration(paths: NukeroPaths = .system, settingsPath: String? = nil) -> Int {
        ActivationExpectation.readSettingsGeneration(path: settingsPath ?? paths.failoverSettingsPath)
    }

    /// Error of `parseBackupsRequest`; messages name at most a server id, never other input.
    public enum BackupsRequestError: Error, CustomStringConvertible, Equatable {
        case invalidJSON
        case invalidField(String)
        case tooManyIds(String)
        case invalidId(String)
        case unknownServer(String)

        public var description: String {
            switch self {
            case .invalidJSON:
                return "Expected a JSON object {\"order\": [ids] | null, \"excluded\": [ids]}"
            case .invalidField(let field):
                return "Field '\(field)' must be an array of server ids"
                    + (field == "order" ? " or null" : "")
            case .tooManyIds(let field):
                return "Field '\(field)' lists more than \(FailoverSettings.backupsMaxIds) servers"
            case .invalidId(let field):
                return "Field '\(field)' contains an empty or over-long server id"
            case .unknownServer(let id):
                return "Unknown server id: \(id)"
            }
        }
    }

    /// Strictly validate `nukero failover backups --stdin` input: `order` is an array of server ids
    /// or `null`/missing (automatic), `excluded` an array (missing = `[]`); every id must be a
    /// non-empty string of at most `backupsMaxIdLength` characters present in `knownIds`.
    /// Duplicates are dropped, keeping the first occurrence.
    public static func parseBackupsRequest(_ raw: String, knownIds: Set<String>) throws
        -> (order: [String]?, excluded: [String]) {
        guard let parsed = try? JSONValue.parse(string: raw), let obj = parsed.objectValue else {
            throw BackupsRequestError.invalidJSON
        }
        func ids(_ field: String, nullable: Bool) throws -> [String]? {
            switch obj[field] {
            case nil:
                return nullable ? nil : []
            case .null?:
                if nullable { return nil }
                throw BackupsRequestError.invalidField(field)
            case .array(let items)?:
                guard items.count <= backupsMaxIds else { throw BackupsRequestError.tooManyIds(field) }
                var out: [String] = []
                var seen = Set<String>()
                for item in items {
                    guard case .string(let id) = item else { throw BackupsRequestError.invalidField(field) }
                    guard !id.isEmpty, id.count <= backupsMaxIdLength else {
                        throw BackupsRequestError.invalidId(field)
                    }
                    guard knownIds.contains(id) else { throw BackupsRequestError.unknownServer(id) }
                    if seen.insert(id).inserted { out.append(id) }
                }
                return out
            default:
                throw BackupsRequestError.invalidField(field)
            }
        }
        let order = try ids("order", nullable: true)
        let excluded = try ids("excluded", nullable: false) ?? []
        return (order, excluded)
    }

    public struct SettingsSnapshot: Equatable, Sendable {
        public let enabled: Bool
        public let failback: Bool
        public let generation: Int
        public let order: [String]?
        public let excluded: [String]
    }

    /// Reads `failover.json` once and extracts all fields instead of parsing the file 4–5 times.
    public static func readSnapshot(paths: NukeroPaths = .system, settingsPath: String? = nil) -> SettingsSnapshot {
        let target = settingsPath ?? paths.failoverSettingsPath
        guard let obj = readObject(path: target) else {
            return SettingsSnapshot(enabled: true, failback: true, generation: 0, order: nil, excluded: [])
        }
        let enabled: Bool = if case .bool(let flag)? = obj["enabled"] { flag } else { true }
        let failback: Bool = if case .bool(let flag)? = obj["failback"] { flag } else { true }
        let generation: Int = if case .int(let n)? = obj["generation"], n >= 0 { Int(n) } else { 0 }
        let order: [String]? = if case .array(let items)? = obj["order"] { sanitizeIds(items) } else { nil }
        let excluded: [String] = if case .array(let items)? = obj["excluded"] { sanitizeIds(items) } else { [] }
        return SettingsSnapshot(enabled: enabled, failback: failback, generation: generation, order: order, excluded: excluded)
    }

    private struct Settings {
        var enabled: Bool
        var failback: Bool
        var generation: Int
        var order: [String]?
        var excluded: [String]
    }

    private static func readSettings(_ target: String) -> Settings {
        let snap = readSnapshot(settingsPath: target)
        return Settings(enabled: snap.enabled, failback: snap.failback, generation: snap.generation, order: snap.order, excluded: snap.excluded)
    }

    private static func write(_ settings: Settings, to target: String) throws {
        let generation = settings.generation + 1
        let payload: JSONValue = .object([
            "enabled": .bool(settings.enabled),
            "failback": .bool(settings.failback),
            "generation": .int(Int64(generation)),
            "order": settings.order.map { .array($0.map(JSONValue.string)) } ?? .null,
            "excluded": .array(settings.excluded.map(JSONValue.string)),
        ])
        var data = try payload.encodeData(pretty: false, sortedKeys: true)
        data.append(0x0A)
        try AtomicFile.write(data, to: target, mode: 0o644)
    }

    private static func sanitizeIds(_ items: [JSONValue]) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        for item in items {
            guard out.count < backupsMaxIds else { break }
            guard case .string(let id) = item, !id.isEmpty, id.count <= backupsMaxIdLength else { continue }
            if seen.insert(id).inserted { out.append(id) }
        }
        return out
    }

    private static func readObject(path: String) -> [String: JSONValue]? {
        guard let data = FileManager.default.contents(atPath: path),
              let parsed = try? JSONValue.parse(data: data) else {
            return nil
        }
        return parsed.objectValue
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

    /// Atomically publish `failover_state.json` (`0644 root:wheel`, volatile `/var/run` without `fsync`).
    public static func publishState(_ data: Data, paths: NukeroPaths = .system, statePath: String? = nil) throws {
        let target = statePath ?? paths.failoverStatePath
        try AtomicFile.write(data, to: target, mode: 0o644, sync: false)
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
        let snap = readSnapshot(paths: paths, settingsPath: settingsPath)
        let state = readStateJSON(paths: paths, statePath: statePath)
        return .object([
            "enabled": .bool(snap.enabled),
            "failback": .bool(snap.failback),
            "order": snap.order.map { .array($0.map(JSONValue.string)) } ?? .null,
            "excluded": .array(snap.excluded.map(JSONValue.string)),
            "state": state ?? .null,
        ])
    }
}
