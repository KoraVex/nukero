import BypassProbeCore
import CoreRuntime
import Foundation
import StateCore
import NukeroSchema

/// Atomic `servers.json` persistence (`0600`) with legacy `xray.json` seeding and `active_server.json` sync.
public enum ServerStore {
    public static let readFailure = "Cannot read servers.json. Preserve the original and restore a verified copy."

    /// Only ENOENT denotes absence. Never interpret denied reads, links, or invalid data as an empty list.
    public static func existingData(_ path: String) throws -> Data? {
        var info = stat()
        guard lstat(path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw ServerCoreError.message("Cannot inspect configuration file")
        }
        guard info.st_mode & S_IFMT == S_IFREG,
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            throw ServerCoreError.message("Cannot read configuration file")
        }
        return data
    }

    private static let empty: [String: JSONValue] = ["activeId": .string(""), "servers": .array([])]

    private static func decode(_ data: Data) throws -> [String: JSONValue] {
        guard let store = try? JSONValue.parse(data: data).objectValue,
              let servers = store["servers"]?.arrayValue,
              store["subscriptions"] == nil || store["subscriptions"]?.arrayValue != nil,
              store["activeId"] == nil || store["activeId"]?.stringValue != nil else {
            throw ServerCoreError.message(readFailure)
        }
        for records in [servers, store["subscriptions"]?.arrayValue ?? []] {
            var ids = Set<String>()
            for record in records {
                guard let id = record["id"]?.stringValue, !id.isEmpty, ids.insert(id).inserted else {
                    throw ServerCoreError.message(readFailure)
                }
            }
        }
        return store
    }

    /// Reading never runs migrations, writes metadata or selects a server.
    public static func load(paths: NukeroPaths = .system, storePath: String? = nil) throws -> [String: JSONValue] {
        do {
            guard let data = try existingData(storePath ?? paths.serversFilePath) else { return empty }
            return try decode(data)
        } catch { throw ServerCoreError.message(readFailure) }
    }

    public static func migrate(paths: NukeroPaths = .system, prober: BypassProbing? = nil) throws {
        try StateLock.withLock(paths: paths) {
            let original = try existingData(paths.serversFilePath)
            var store = try original.map(decode) ?? empty
            var changed = false
            if original == nil, let data = try existingData(paths.xrayConfPath),
               !String(decoding: data, as: UTF8.self).contains("REPLACE_WITH_UUID") {
                guard let config = try? JSONValue.parse(data: data).objectValue,
                      let profile = try? ServerProfileBuilder.parseXrayServerJSON(config, defaultName: "Основной сервер", prober: prober)
                else { throw ServerCoreError.message("Cannot migrate legacy xray.json") }
                store["servers"] = .array([.object(profile)])
                store["activeId"] = profile["id"]
                changed = true
            }
            var records = store["servers"]?.arrayValue ?? []
            for index in records.indices {
                if var server = records[index].objectValue, TLSVerification.migrate(profile: &server) {
                    records[index] = .object(server)
                    changed = true
                }
            }
            if changed || original == nil {
                store["servers"] = .array(records)
                try save(store, paths: paths)
            }
        }
    }

    public static func needsReconnect(_ store: [String: JSONValue], paths: NukeroPaths) -> Bool {
        store["pendingConfigRevision"]?.stringValue != nil ||
            FileManager.default.fileExists(atPath: paths.needsReconnectPath)
    }

    /// The persisted revision survives reboot. The legacy marker may be absent
    /// or newer than the durable store if an interrupted refresh never committed.
    public static func confirmApplied(_ store: [String: JSONValue], paths: NukeroPaths) throws {
        guard needsReconnect(store, paths: paths) else { return }
        var current = try load(paths: paths)
        guard current["pendingConfigRevision"] == store["pendingConfigRevision"] else {
            throw ServerCoreError.message("Pending configuration changed")
        }
        if let revision = store["pendingConfigRevision"]?.stringValue {
            current["appliedConfigRevision"] = .string(revision)
            current.removeValue(forKey: "pendingConfigRevision")
            try save(current, paths: paths)
        }
        if try existingData(paths.needsReconnectPath) != nil {
            try FileManager.default.removeItem(atPath: paths.needsReconnectPath)
        }
    }

    /// Save server profiles to `servers.json` with mode `0600` (`root:wheel`).
    public static func save(
        _ store: [String: JSONValue],
        paths: NukeroPaths = .system,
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
