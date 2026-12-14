import BypassProbeCore
import CoreRuntime
import Foundation
import StateCore
import VPNGuardSchema

/// Atomic `servers.json` persistence (`0600`) with legacy `xray.json` seeding and `active_server.json` sync.
/// Matches `src/vpnguard_core/server_store.py` 1:1.
public enum ServerStore {
    /// Load server profiles from `servers.json`, migrating `xray.json` if empty.
    /// Lock-free read-only callers MUST pass `persistIfMigrated: false`.
    public static func load(
        paths: VPNGuardPaths = .system,
        storePath: String? = nil,
        persistIfMigrated: Bool = true,
        prober: BypassProbing? = nil
    ) -> [String: JSONValue] {
        let targetPath = storePath ?? paths.serversFilePath
        let fm = FileManager.default
        var store: [String: JSONValue]? = nil
        var changed = false

        if fm.fileExists(atPath: targetPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: targetPath)),
           let parsed = try? JSONValue.parse(data: data),
           let obj = parsed.objectValue,
           obj["servers"] != nil {
            store = obj
        }

        if store == nil {
            store = [
                "activeId": .string(""),
                "servers": .array([]),
            ]
        }

        var resolved = store ?? ["activeId": .string(""), "servers": .array([])]

        let currentServers = resolved["servers"]?.arrayValue ?? []
        if currentServers.isEmpty && targetPath == paths.serversFilePath && fm.fileExists(atPath: paths.xrayConfPath) {
            if let data = try? Data(contentsOf: URL(fileURLWithPath: paths.xrayConfPath)),
               let parsed = try? JSONValue.parse(data: data),
               let primaryCfg = parsed.objectValue,
               let migrated = try? ServerProfileBuilder.parseXrayServerJSON(
                   primaryCfg,
                   defaultName: "Основной сервер",
                   prober: prober
               ) {
                resolved["servers"] = .array([.object(migrated)])
                resolved["activeId"] = migrated["id"] ?? .string("")
                changed = true
            }
        }

        let activeId = resolved["activeId"]?.stringValue ?? ""
        let serversAfter = resolved["servers"]?.arrayValue ?? []
        if activeId.isEmpty, let firstId = serversAfter.first?.objectValue?["id"]?.stringValue, !firstId.isEmpty {
            resolved["activeId"] = .string(firstId)
            changed = true
        }

        if changed && persistIfMigrated {
            try? save(resolved, paths: paths, storePath: targetPath)
        }

        return resolved
    }

    /// Save server profiles to `servers.json` with mode `0600` (`root:wheel`).
    public static func save(
        _ store: [String: JSONValue],
        paths: VPNGuardPaths = .system,
        storePath: String? = nil
    ) throws {
        let targetPath = storePath ?? paths.serversFilePath
        let encoded = try JSONValue.object(store).encodeData(pretty: true, sortedKeys: false)
        try AtomicFile.write(encoded, to: targetPath, mode: 0o600)
        if targetPath == paths.serversFilePath {
            RelayEndpointResolver.syncActiveServerMetadata(store: store, paths: paths)
        }
    }
}
