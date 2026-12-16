import Foundation
import NukeroSchema

/// Backup server order for automatic failover, as the app shows it. Mirrors
/// `FailoverMonitor.candidates`: the owner's `order` first (in that order), then the rest by the
/// automatic rule — the other engine first (an AmneziaWG outage is usually UDP being dropped,
/// which Xray over TCP survives), then by latency. `excluded` servers are never picked.
public enum FailoverPreview {
    /// Every server except the active one, in the order the backup sheet lists them
    /// (excluded and unreachable ones included, so the owner can still place them).
    public static func displayOrder(
        servers: [ServerProfile],
        activeId: String?,
        latencies: [String: ServerPingResult],
        order: [String]? = nil
    ) -> [ServerProfile] {
        let activeEngine = servers.first { $0.id == activeId }?.engineKind
        var rank: [String: Int] = [:]
        for (index, id) in (order ?? []).enumerated() where rank[id] == nil {
            rank[id] = index
        }
        return servers
            .filter { $0.id != activeId }
            .sorted { a, b in
                switch (rank[a.id], rank[b.id]) {
                case let (ra?, rb?): return ra < rb
                case (.some, nil): return true
                case (nil, .some): return false
                case (nil, nil): break
                }
                let aOther = activeEngine != nil && a.engineKind != activeEngine
                let bOther = activeEngine != nil && b.engineKind != activeEngine
                if aOther != bOther { return aOther }
                let la = latencies[a.id].flatMap { $0.reachable ? $0.latencyMs : nil } ?? Int.max
                let lb = latencies[b.id].flatMap { $0.reachable ? $0.latencyMs : nil } ?? Int.max
                if la != lb { return la < lb }
                return a.id < b.id
            }
    }

    /// Servers failover could switch to right now, best first.
    public static func ranked(
        servers: [ServerProfile],
        activeId: String?,
        latencies: [String: ServerPingResult],
        order: [String]? = nil,
        excluded: Set<String> = []
    ) -> [ServerProfile] {
        displayOrder(servers: servers, activeId: activeId, latencies: latencies, order: order)
            .filter { !excluded.contains($0.id) && (latencies[$0.id]?.reachable ?? true) }
    }

    public static func next(
        servers: [ServerProfile],
        activeId: String?,
        latencies: [String: ServerPingResult],
        order: [String]? = nil,
        excluded: Set<String> = []
    ) -> ServerProfile? {
        ranked(servers: servers, activeId: activeId, latencies: latencies, order: order, excluded: excluded).first
    }
}
