import Foundation
import Observation

/// Reads and writes `~/Library/Application Support/Nukero/traffic-history.json` (`0600`, atomic).
public struct TrafficHistoryStore: Sendable {
    public static let maxFileBytes = 4 * 1024 * 1024

    public let fileURL: URL

    public init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
            self.fileURL = appSupport.appendingPathComponent("Nukero/traffic-history.json")
        }
    }

    /// A missing, oversized, unreadable or invalid file yields an empty history (the bad file is left aside as `.corrupt`).
    public func load() -> TrafficHistory {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: fileURL.path),
              attrs[.type] as? FileAttributeType == .typeRegular
        else { return TrafficHistory() }
        if let size = attrs[.size] as? Int, size > Self.maxFileBytes {
            setAside()
            return TrafficHistory()
        }
        guard let data = try? Data(contentsOf: fileURL),
              let history = try? JSONDecoder().decode(TrafficHistory.self, from: data),
              history.isValid
        else {
            setAside()
            return TrafficHistory()
        }
        return history
    }

    public func save(_ history: TrafficHistory) throws {
        let fm = FileManager.default
        let dir = fileURL.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(history)
        let tmp = dir.appendingPathComponent(".traffic-history.\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        do {
            _ = try fm.replaceItemAt(fileURL, withItemAt: tmp)
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }

    public func delete() {
        try? FileManager.default.removeItem(at: fileURL)
    }

    private func setAside() {
        let fm = FileManager.default
        let corrupt = fileURL.appendingPathExtension("corrupt")
        try? fm.removeItem(at: corrupt)
        try? fm.moveItem(at: fileURL, to: corrupt)
    }
}

/// Samples sing-box's cumulative counters while protection is on and folds them into `TrafficHistory`.
///
/// The status poller reports the protection state, sing-box PID and active server; the recorder samples
/// every `interval` while protection is active and saves the file after each change.
@MainActor
@Observable
public final class TrafficHistoryRecorder {
    public static let shared = TrafficHistoryRecorder()
    public static let enabledKey = "trafficHistoryEnabled"
    public static let interval: Duration = .seconds(30)

    public private(set) var history: TrafficHistory

    @ObservationIgnored private let store: TrafficHistoryStore
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var active = false
    @ObservationIgnored private var pid: Int?
    @ObservationIgnored private var serverId: String?
    @ObservationIgnored private var sampling = false

    public init(store: TrafficHistoryStore = TrafficHistoryStore()) {
        self.store = store
        self.history = store.load()
    }

    public static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Called after every successful status refresh.
    public func statusDidChange(protectionActive: Bool, singboxPid: Int?, serverId: String?) {
        let wasActive = active
        active = protectionActive && Self.isEnabled
        if active {
            pid = singboxPid
            self.serverId = serverId
            startLoopIfNeeded()
        } else if wasActive {
            stopLoop()
            history.endSession()
            persist()
        }
    }

    /// The owner turned the setting on or off.
    public func setEnabled(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
        if !enabled {
            stopLoop()
            active = false
            history.forgetCursor()
            persist()
        }
    }

    public func clear() {
        // The cursor goes too: counting restarts from the current sing-box totals, never from the cleared past.
        history.clear()
        store.delete()
        persist()
    }

    private func startLoopIfNeeded() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                await self?.sample()
                try? await Task.sleep(for: Self.interval)
            }
        }
    }

    private func stopLoop() {
        loop?.cancel()
        loop = nil
    }

    private func sample() async {
        guard active, !sampling else { return }
        sampling = true
        defer { sampling = false }
        guard let snapshot = await TrafficMonitorService.shared.fetchSnapshot(), active else { return }
        let connections = snapshot.connections.map {
            TrafficHistory.Connection(id: $0.id, bytes: max(0, $0.download) + max(0, $0.upload), isProxy: $0.isProxy)
        }
        let changed = history.ingest(
            pid: pid,
            downloadTotal: snapshot.downloadTotal,
            uploadTotal: snapshot.uploadTotal,
            connections: connections,
            serverId: serverId,
            at: Date()
        )
        if changed { persist() }
    }

    private func persist() {
        try? store.save(history)
    }
}
