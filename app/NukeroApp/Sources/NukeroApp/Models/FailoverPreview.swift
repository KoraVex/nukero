import Foundation
import NukeroSchema

/// The server automatic failover would pick right now, for the Overview's caption. Mirrors
/// `FailoverMonitor.candidates`: reachable servers other than the active one, the other engine first
/// (an AmneziaWG outage is usually UDP being dropped, which Xray over TCP survives), then by latency.
public enum FailoverPreview {
    public static func ranked(
        servers: [ServerProfile],
        activeId: String?,
        latencies: [String: ServerPingResult],
        excluded: Set<String> = []
    ) -> [ServerProfile] {
        let activeEngine = servers.first { $0.id == activeId }?.engineKind
        return servers
            .filter { $0.id != activeId && !excluded.contains($0.id) && (latencies[$0.id]?.reachable ?? true) }
            .sorted { a, b in
                let aOther = activeEngine != nil && a.engineKind != activeEngine
                let bOther = activeEngine != nil && b.engineKind != activeEngine
                if aOther != bOther { return aOther }
                let la = latencies[a.id]?.latencyMs ?? Int.max
                let lb = latencies[b.id]?.latencyMs ?? Int.max
                if la != lb { return la < lb }
                return a.id < b.id
            }
    }

    public static func next(
        servers: [ServerProfile],
        activeId: String?,
        latencies: [String: ServerPingResult],
        excluded: Set<String> = []
    ) -> ServerProfile? {
        ranked(servers: servers, activeId: activeId, latencies: latencies, excluded: excluded).first
    }
}
