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

protocol TrafficHistoryStorage: Sendable {
    func load() -> TrafficHistory
    func save(_ history: TrafficHistory) throws
}

extension TrafficHistoryStore: TrafficHistoryStorage {}

private actor TrafficHistoryIO {
    private let store: any TrafficHistoryStorage
    init(store: any TrafficHistoryStorage) { self.store = store }
    func load() -> TrafficHistory { store.load() }
    func save(_ history: TrafficHistory) throws { try store.save(history) }
}

/// Samples sing-box counters on a single session and coalesces disk updates.
@MainActor
@Observable
public final class TrafficHistoryRecorder {
    public static let shared = TrafficHistoryRecorder()
    public static let enabledKey = "trafficHistoryEnabled"
    public static let interval: Duration = .seconds(30)
    private static let minSaveInterval: TimeInterval = 180

    public private(set) var history = TrafficHistory()
    public private(set) var historyRevision: UInt64 = 0

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let io: TrafficHistoryIO
    @ObservationIgnored private let snapshotProvider: @MainActor () async -> ClashConnectionSnapshot?
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var writeTask: Task<Void, Error>?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var protectionActive = false
    @ObservationIgnored private var active = false
    @ObservationIgnored private var pid: Int?
    @ObservationIgnored private var serverId: String?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var pendingCursor: CursorChange?
    @ObservationIgnored private var isDirty = false
    @ObservationIgnored private var lastSavedAt: Date = .distantPast

    private enum CursorChange { case forget, end }

    public convenience init(store: TrafficHistoryStore = TrafficHistoryStore()) {
        self.init(storage: store, defaults: .standard)
    }

    init(storage: any TrafficHistoryStorage, defaults: UserDefaults,
         snapshotProvider: @escaping @MainActor () async -> ClashConnectionSnapshot? = {
            let monitor = TrafficMonitorService.shared
            if let recent = monitor.recentSnapshot(maxAge: 5) { return recent }
            return await monitor.fetchSnapshot()
         }) {
        self.defaults = defaults
        self.snapshotProvider = snapshotProvider
        self.io = TrafficHistoryIO(store: storage)
        self.loadTask = Task { [weak self, io] in
            let diskHistory = await io.load()
            guard let self, !Task.isCancelled else { return }
            self.history = diskHistory
            self.historyRevision &+= 1
            self.loadTask = nil
            if let change = self.pendingCursor {
                self.pendingCursor = nil
                self.changeCursor(change)
            }
        }
    }

    public static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    public func statusDidChange(protectionActive: Bool, singboxPid: Int?, serverId: String?) {
        self.protectionActive = protectionActive
        let enabled = defaults.object(forKey: Self.enabledKey) as? Bool ?? true
        let next = protectionActive && enabled
        guard active != next || pid != singboxPid || self.serverId != serverId else { return }
        let wasActive = active
        stopLoop()
        pid = singboxPid
        self.serverId = serverId
        active = next
        if active {
            loop = Task { [weak self] in
                while !Task.isCancelled {
                    await self?.sample()
                    try? await Task.sleep(for: Self.interval)
                }
            }
        } else if wasActive {
            changeCursor(enabled ? .end : .forget)
        }
    }

    public func setEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Self.enabledKey)
        if enabled {
            statusDidChange(protectionActive: protectionActive, singboxPid: pid, serverId: serverId)
        } else {
            stopLoop()
            active = false
            changeCursor(.forget)
        }
    }

    private func changeCursor(_ change: CursorChange) {
        if loadTask != nil {
            if pendingCursor != .forget { pendingCursor = change }
            return
        }
        switch change {
        case .forget: history.forgetCursor()
        case .end: history.endSession()
        }
        changed(force: true)
    }

    public func clear() {
        generation &+= 1
        loadTask?.cancel()
        loadTask = nil
        pendingCursor = nil
        history.clear()
        // Atomic replacement avoids an intermediate file deletion and orders clear after any older write.
        changed(force: true)
    }

    private func stopLoop() {
        generation &+= 1
        loop?.cancel()
        loop = nil
    }

    private func sample() async {
        let expected = generation
        await loadTask?.value
        guard active, !Task.isCancelled, expected == generation,
              let snapshot = await snapshotProvider(), active, !Task.isCancelled, expected == generation else { return }
        let connections = snapshot.connections.map {
            TrafficHistory.Connection(id: $0.id, bytes: max(0, $0.download) + max(0, $0.upload), isProxy: $0.isProxy)
        }
        if history.ingest(pid: pid, downloadTotal: snapshot.downloadTotal, uploadTotal: snapshot.uploadTotal,
                          connections: connections, serverId: serverId, at: Date()) {
            changed(force: false)
        }
    }

    private func changed(force: Bool) {
        historyRevision &+= 1
        isDirty = true
        if force || Date().timeIntervalSince(lastSavedAt) >= Self.minSaveInterval {
            startWrite()
        }
    }

    /// One writer drains the newest revision. A failed write stays dirty for the next flush.
    private func startWrite() {
        guard writeTask == nil, isDirty else { return }
        writeTask = Task {
            defer { writeTask = nil }
            while isDirty {
                let revision = historyRevision
                do {
                    try await io.save(history)
                } catch {
                    if historyRevision != revision { continue }
                    throw error
                }
                lastSavedAt = Date()
                if historyRevision == revision { isDirty = false }
            }
        }
    }

    func flush() async throws {
        await loadTask?.value
        while isDirty {
            startWrite()
            try await writeTask?.value
        }
    }
}
