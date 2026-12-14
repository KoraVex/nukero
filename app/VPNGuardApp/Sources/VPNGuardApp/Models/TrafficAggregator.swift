import Foundation

public enum TrafficFilterRoute: String, CaseIterable, Identifiable, Sendable {
    case all = "Все"
    case proxy = "Туннель"
    case direct = "Напрямую"

    public var id: String { rawValue }

    /// Display name in the chosen language (the raw value is the stable Russian key).
    public var title: String { L(rawValue) }
}

public struct GroupedTrafficEntry: Identifiable, Sendable {
    public let id: String
    public let processName: String
    public let processPath: String?
    public let destinationHost: String
    public let destinationIp: String?
    public let isProxy: Bool
    public let outboundTag: String
    public let connectionCount: Int
    public let totalDownload: Int64
    public let totalUpload: Int64
    public let connectionIds: [String]
    public let sampleConnection: ClashConnection
}

public enum TrafficAggregator {
    public static func aggregate(
        connections: [ClashConnection],
        filter: TrafficFilterRoute,
        searchQuery: String
    ) -> (filtered: [ClashConnection], grouped: [GroupedTrafficEntry]) {
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        let filtered = connections.filter { conn in
            switch filter {
            case .all:
                break
            case .proxy:
                if !conn.isProxy { return false }
            case .direct:
                if conn.isProxy { return false }
            }

            if !query.isEmpty {
                let matchesProcess = conn.processName.lowercased().contains(query)
                let matchesPath = conn.metadata.processPath?.lowercased().contains(query) ?? false
                let matchesHost = conn.destinationHost.lowercased().contains(query)
                let matchesIp = conn.metadata.destinationIP?.lowercased().contains(query) ?? false
                let matchesPort = conn.metadata.destinationPort?.lowercased().contains(query) ?? false
                return matchesProcess || matchesPath || matchesHost || matchesIp || matchesPort
            }

            return true
        }

        var buckets: [String: [ClashConnection]] = [:]
        for conn in filtered {
            let canonical = conn.metadata.processPath.map { VPNGuardViewModel.canonicalProcessTarget(from: $0).path } ?? conn.processName
            let key = "\(canonical)|\(conn.destinationHost)|\(conn.isProxy ? "1" : "0")"
            buckets[key, default: []].append(conn)
        }

        let grouped = buckets.map { key, items in
            let first = items[0]
            let canonicalName = first.metadata.processPath.map { VPNGuardViewModel.canonicalProcessTarget(from: $0).name } ?? first.processName
            let totalDown = items.reduce(Int64(0)) { $0 + $1.download }
            let totalUp = items.reduce(Int64(0)) { $0 + $1.upload }
            return GroupedTrafficEntry(
                id: key,
                processName: canonicalName,
                processPath: first.metadata.processPath,
                destinationHost: first.destinationHost,
                destinationIp: first.metadata.destinationIP,
                isProxy: first.isProxy,
                outboundTag: first.outboundTag,
                connectionCount: items.count,
                totalDownload: totalDown,
                totalUpload: totalUp,
                connectionIds: items.map(\.id),
                sampleConnection: first
            )
        }
        .sorted { ($0.totalDownload + $0.totalUpload) > ($1.totalDownload + $1.totalUpload) }

        return (filtered, grouped)
    }

    public static func aggregateAsync(
        connections: [ClashConnection],
        filter: TrafficFilterRoute,
        searchQuery: String
    ) async -> (filtered: [ClashConnection], grouped: [GroupedTrafficEntry]) {
        await Task.detached(priority: .userInitiated) {
            aggregate(connections: connections, filter: filter, searchQuery: searchQuery)
        }.value
    }
}
