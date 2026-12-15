import Foundation
import VPNGuardSchema

public enum ServerSortMode: String, CaseIterable, Identifiable, Sendable {
    case manual
    case latencyAsc
    case nameAsc

    public var id: String { rawValue }
}

public enum ClipboardImportAction: Equatable, Sendable {
    case server(String)
    case subscription(String)
    case httpProxyWithWarning(String)
    case ambiguous(String)
}

public enum ServerListSorting {
    /// Display-only sorting within a group. Never mutates `servers.json` order.
    /// For `.latencyAsc`: reachable servers sorted by ascending RTT, then servers without
    /// ping data, then unreachable servers (ties broken by case-insensitive name).
    public static func sort(
        _ servers: [ServerProfile],
        mode: ServerSortMode,
        latencies: [String: ServerPingResult]
    ) -> [ServerProfile] {
        switch mode {
        case .manual:
            return servers
        case .nameAsc:
            return servers.sorted { a, b in
                a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        case .latencyAsc:
            return servers.sorted { a, b in
                let rankA = latencyRank(for: latencies[a.id])
                let rankB = latencyRank(for: latencies[b.id])
                if rankA.bucket != rankB.bucket {
                    return rankA.bucket < rankB.bucket
                }
                if rankA.ms != rankB.ms {
                    return rankA.ms < rankB.ms
                }
                return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
            }
        }
    }

    private static func latencyRank(for ping: ServerPingResult?) -> (bucket: Int, ms: Int) {
        guard let ping else {
            return (1, Int.max) // no data
        }
        if ping.reachable, let ms = ping.latencyMs {
            return (0, ms) // reachable
        }
        return (2, Int.max) // unreachable
    }

    /// Filters servers by name, host, protocol, transport, or subscription name.
    public static func filter(
        _ servers: [ServerProfile],
        query: String,
        subscriptionNames: [String: String] = [:]
    ) -> [ServerProfile] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return servers }
        return servers.filter { srv in
            if srv.name.localizedCaseInsensitiveContains(needle) { return true }
            if srv.host.localizedCaseInsensitiveContains(needle) { return true }
            if srv.protocol.localizedCaseInsensitiveContains(needle) { return true }
            if srv.transport.localizedCaseInsensitiveContains(needle) { return true }
            if let subId = srv.subscriptionId,
               let subName = subscriptionNames[subId],
               subName.localizedCaseInsensitiveContains(needle) {
                return true
            }
            return false
        }
    }

    /// Picks the fastest reachable server from `latencies`.
    public static func fastestServer(
        in servers: [ServerProfile],
        latencies: [String: ServerPingResult]
    ) -> ServerProfile? {
        servers
            .compactMap { srv -> (ServerProfile, Int)? in
                guard let ping = latencies[srv.id], ping.reachable, let ms = ping.latencyMs else {
                    return nil
                }
                return (srv, ms)
            }
            .min { lhs, rhs in
                if lhs.1 != rhs.1 { return lhs.1 < rhs.1 }
                return lhs.0.name.localizedCaseInsensitiveCompare(rhs.0.name) == .orderedAscending
            }?
            .0
    }
}

public enum ClipboardImportClassifier {
    /// Classifies clipboard text for one-click import without silently importing unknown payloads.
    public static func classify(_ raw: String) -> ClipboardImportAction {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .ambiguous("") }

        let lowered = trimmed.lowercased()
        let directServerPrefixes = [
            "vless://", "trojan://", "vmess://", "ss://",
            "socks://", "socks5://", "hysteria2://", "hy2://", "vpn://",
        ]
        if directServerPrefixes.contains(where: { lowered.hasPrefix($0) }) {
            return .server(trimmed)
        }
        if trimmed.hasPrefix("{") || looksLikeWGConf(trimmed) {
            return .server(trimmed)
        }
        if lowered.hasPrefix("https://"),
           !trimmed.contains(where: \.isWhitespace),
           let url = URL(string: trimmed),
           let host = url.host, !host.isEmpty {
            return .subscription(trimmed)
        }
        if lowered.hasPrefix("http://"),
           !trimmed.contains(where: \.isWhitespace),
           let comps = URLComponents(string: trimmed),
           let host = comps.host, !host.isEmpty {
            let hasCreds = comps.user != nil || comps.password != nil
            let hasNonWebPort = comps.port.map { $0 != 80 && $0 != 443 } ?? false
            let emptyPath = comps.path.isEmpty || comps.path == "/"
            if (hasCreds || hasNonWebPort) && emptyPath {
                return .httpProxyWithWarning(trimmed)
            }
        }
        return .ambiguous(trimmed)
    }

    private static func looksLikeWGConf(_ text: String) -> Bool {
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") || line.hasPrefix(";") { continue }
            return line.lowercased() == "[interface]"
        }
        return false
    }
}
