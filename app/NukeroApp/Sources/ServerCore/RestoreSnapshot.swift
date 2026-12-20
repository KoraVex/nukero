import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Captured under StateLock before the first write. Absent files must be absent again after rollback.
struct RestoreSnapshot {
    private struct Entry {
        let path: String
        let data: Data?
        let mode: mode_t
        let group: String?
    }
    private let entries: [Entry]
    let directory: URL

    init(paths: NukeroPaths) throws {
        let files: [(String, mode_t, String?)] = [
            (paths.serversFilePath, 0o600, nil), (paths.rulesFilePath, 0o644, nil),
            (paths.activeServerMetaPath, 0o600, nil), (paths.needsReconnectPath, 0o600, nil),
            (paths.singboxConfPath, 0o600, nil), (paths.pfEgressFile, 0o644, nil),
            (paths.xrayConfPath, 0o640, "nukero-proxy"), (paths.awgConfPath, 0o640, "nukero-proxy")
        ]
        entries = try files.map { path, mode, group in
            Entry(path: path, data: try ServerStore.existingData(path), mode: mode, group: group)
        }
        directory = URL(fileURLWithPath: paths.etcDir).appendingPathComponent("restore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        for entry in entries {
            let name = (entry.path as NSString).lastPathComponent
            let copy = directory.appendingPathComponent(name + (entry.data == nil ? ".absent" : ""))
            try AtomicFile.write(entry.data ?? Data(), to: copy.path, mode: 0o600)
        }
    }

    func rollback() -> [String] {
        var failed: [String] = []
        for entry in entries {
            let name = (entry.path as NSString).lastPathComponent
            do {
                if try ServerStore.existingData(entry.path) == entry.data { continue }
                if let data = entry.data {
                    try AtomicFile.write(data, to: entry.path, mode: entry.mode, groupName: entry.group)
                } else {
                    try FileManager.default.removeItem(atPath: entry.path)
                }
                if try ServerStore.existingData(entry.path) != entry.data { failed.append(name) }
            } catch { failed.append(name) }
        }
        return failed
    }
}
