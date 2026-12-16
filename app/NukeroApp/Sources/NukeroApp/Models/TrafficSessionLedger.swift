import Foundation

/// What the protection session spent, built from Clash API snapshots for the Overview's «Интернет» card.
///
/// The Clash API only lists open connections, so the ledger keeps each connection's last byte counters
/// and adds the growth to its app (or to «direct» when the connection bypassed the tunnel). A drop in
/// Clash's session totals means sing-box restarted — a new session — and resets everything.
public struct TrafficSessionLedger: Equatable, Sendable {
    public struct AppShare: Equatable, Sendable, Identifiable {
        public let name: String
        public let bytes: Int64
        public var id: String { name }
    }

    /// Speed samples kept for the bar strip (about one per second).
    public static let historyLength = 20

    public private(set) var bytesByApp: [String: Int64] = [:]
    public private(set) var directBytes: Int64 = 0
    public private(set) var sessionTotal: Int64 = 0
    public private(set) var downloadHistory: [Int64] = []
    public private(set) var uploadHistory: [Int64] = []
    private var lastSeen: [String: Int64] = [:]

    public init() {}

    /// Fold one `/connections` snapshot in. `appName` maps a connection to the app shown to the user.
    public mutating func ingest(
        connections: [ClashConnection],
        downloadTotal: Int64,
        uploadTotal: Int64,
        appName: (ClashConnection) -> String
    ) {
        let total = max(0, downloadTotal) + max(0, uploadTotal)
        if total < sessionTotal {
            resetSession()
        }
        sessionTotal = total

        var seen: [String: Int64] = [:]
        seen.reserveCapacity(connections.count)
        for connection in connections {
            let bytes = max(0, connection.download) + max(0, connection.upload)
            seen[connection.id] = bytes
            let previous = lastSeen[connection.id] ?? 0
            let delta = bytes >= previous ? bytes - previous : bytes
            guard delta > 0 else { continue }
            if connection.isProxy {
                bytesByApp[Self.displayName(appName(connection)), default: 0] += delta
            } else {
                directBytes += delta
            }
        }
        lastSeen = seen
    }

    /// Turns a process target into a short label: drops a trailing
    /// "(user)" suffix (it can carry the macOS account name) and folds
    /// WebKit helper processes into one readable entry.
    public static func displayName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespaces)
        if name.hasSuffix(")"), let open = name.range(of: " (", options: .backwards) {
            name = String(name[..<open.lowerBound])
        }
        if name.hasPrefix("com.apple.WebKit.") || name == "com.apple.WebKit" {
            return "Safari / WebKit"
        }
        return name.isEmpty ? raw : name
    }

    /// Record one `/traffic` frame (bytes per second).
    public mutating func recordSpeed(download: Int64, upload: Int64) {
        downloadHistory.append(max(0, download))
        uploadHistory.append(max(0, upload))
        if downloadHistory.count > Self.historyLength { downloadHistory.removeFirst(downloadHistory.count - Self.historyLength) }
        if uploadHistory.count > Self.historyLength { uploadHistory.removeFirst(uploadHistory.count - Self.historyLength) }
    }

    /// The biggest tunnel users, then one «rest» share so the shares add up to the session total
    /// (the rest also holds traffic from before the window was open).
    public func topApps(_ limit: Int = 3) -> (apps: [AppShare], rest: Int64) {
        let sorted = bytesByApp
            .map { AppShare(name: $0.key, bytes: $0.value) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.name < $1.name }
        let top = Array(sorted.prefix(limit))
        let counted = top.reduce(Int64(0)) { $0 + $1.bytes }
        return (top, max(0, sessionTotal - counted))
    }

    public mutating func resetSession() {
        bytesByApp = [:]
        directBytes = 0
        sessionTotal = 0
        lastSeen = [:]
    }
}
