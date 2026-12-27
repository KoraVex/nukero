import Foundation

/// Accumulated traffic by local calendar day and by server, built from sing-box's cumulative Clash API counters.
///
/// Privacy: only byte counts are kept — per day, the direct share and the tunnel share per server id.
/// No domains, IP addresses or apps are ever stored, so the history is not a log of visited sites.
///
/// Counting: sing-box's `downloadTotal`/`uploadTotal` grow for the whole life of the daemon, so the
/// growth between two samples is exact even when connections opened and closed in between. A new
/// sing-box process (another PID) or a counter that went down starts a new session: its whole total is
/// new traffic. The direct share comes from the open connections that bypass the tunnel; traffic of
/// connections that closed between samples is counted as tunnel traffic (the default route).
public struct TrafficHistory: Codable, Equatable, Sendable {
    public struct Day: Codable, Equatable, Sendable {
        public var download: Int64 = 0
        public var upload: Int64 = 0
        /// Bytes (both directions) that bypassed the tunnel.
        public var direct: Int64 = 0
        /// Tunnel bytes (both directions) per server id.
        public var servers: [String: Int64] = [:]

        public init() {}

        public var total: Int64 { download + upload }
        public var tunnel: Int64 { max(0, total - direct) }
    }

    /// Where the previous sample left off.
    public struct Cursor: Codable, Equatable, Sendable {
        public var pid: Int?
        public var download: Int64
        public var upload: Int64
        /// Last byte counters of open direct connections, by Clash connection id.
        public var direct: [String: Int64]
    }

    /// One open connection as the sampler sees it.
    public struct Connection: Equatable, Sendable {
        public let id: String
        public let bytes: Int64
        public let isProxy: Bool

        public init(id: String, bytes: Int64, isProxy: Bool) {
            self.id = id
            self.bytes = bytes
            self.isProxy = isProxy
        }
    }

    public static let retentionDays = 365
    /// Growth above this between two samples (≈ 10 Gbit/s for a whole day) is a counter glitch, not traffic.
    public static let maxDeltaPerSample: Int64 = 100 * 1024 * 1024 * 1024 * 1024
    /// Server id used when the active server is unknown.
    public static let unknownServer = "unknown"

    public static let currentVersion = 1
    public var version: Int = Self.currentVersion
    /// Days keyed by local `yyyy-MM-dd`.
    public private(set) var days: [String: Day] = [:]
    public private(set) var cursor: Cursor?

    public init() {}

    public var isEmpty: Bool { days.isEmpty }

    // MARK: - Recording

    /// Fold one counter sample in. Returns true when the history changed (counted bytes or moved the cursor).
    @discardableResult
    public mutating func ingest(
        pid: Int?,
        downloadTotal: Int64,
        uploadTotal: Int64,
        connections: [Connection],
        serverId: String?,
        at date: Date,
        calendar: Calendar = .current
    ) -> Bool {
        let download = max(0, downloadTotal)
        let upload = max(0, uploadTotal)
        var directNow: [String: Int64] = [:]
        for connection in connections where !connection.isProxy {
            directNow[connection.id] = max(0, connection.bytes)
        }
        var next = Cursor(pid: pid, download: download, upload: upload, direct: directNow)

        guard let previous = cursor else {
            // The very first sample: what sing-box counted before is of unknown date, so it is not counted.
            cursor = next
            return true
        }

        // A cursor without a PID adopts the next one: it follows `endSession` or a counter drop seen
        // before the status poll reported the new process, which must not count the session twice.
        let countersGrew = download >= previous.download && upload >= previous.upload
        let sameSession = countersGrew && (previous.pid == nil || previous.pid == pid)
        if !countersGrew, previous.pid == pid { next.pid = nil }
        let base = sameSession ? previous : Cursor(pid: pid, download: 0, upload: 0, direct: [:])
        let downDelta = download - base.download
        let upDelta = upload - base.upload
        cursor = next

        guard downDelta <= Self.maxDeltaPerSample, upDelta <= Self.maxDeltaPerSample else { return true }
        let totalDelta = downDelta + upDelta
        guard totalDelta > 0 else { return previous != next }

        var directDelta: Int64 = 0
        for (id, bytes) in directNow {
            let before = base.direct[id] ?? 0
            directDelta += min(totalDelta - directDelta, bytes >= before ? bytes - before : bytes)
            if directDelta == totalDelta { break }
        }

        let key = Self.dayKey(for: date, calendar: calendar)
        if days[key] == nil { prune(now: date, calendar: calendar) }
        var day = days[key] ?? Day()
        day.download += downDelta
        day.upload += upDelta
        day.direct += directDelta
        let tunnel = totalDelta - directDelta
        if tunnel > 0 {
            let server = (serverId?.isEmpty == false ? serverId : nil) ?? Self.unknownServer
            day.servers[server, default: 0] += tunnel
        }
        days[key] = day
        return true
    }

    /// Protection went off and sing-box stopped: the next process starts from zero, so its whole
    /// total is new traffic (unlike the very first sample, whose earlier bytes are of unknown date).
    public mutating func endSession() {
        cursor = Cursor(pid: nil, download: 0, upload: 0, direct: [:])
    }

    /// Forget where counting stopped, so the next sample is a fresh start that counts nothing
    /// (used when recording is turned back on: the bytes in between were not meant to be kept).
    public mutating func forgetCursor() {
        cursor = nil
    }

    public mutating func clear() {
        days = [:]
        cursor = nil
    }

    // MARK: - Reading

    public struct DayPoint: Identifiable, Equatable, Sendable {
        public let date: Date
        public let tunnel: Int64
        public let direct: Int64
        public var id: Date { date }
        public var total: Int64 { tunnel + direct }
    }

    public struct ServerShare: Identifiable, Equatable, Sendable {
        public let serverId: String
        public let bytes: Int64
        public var id: String { serverId }
    }

    public struct Summary: Equatable, Sendable {
        public var download: Int64 = 0
        public var upload: Int64 = 0
        public var tunnel: Int64 = 0
        public var direct: Int64 = 0
        public var total: Int64 { download + upload }
    }

    public struct Snapshot: Equatable, Sendable {
        public let series: [DayPoint]
        public let summary: Summary
        public let shares: [ServerShare]
    }

    /// Computes daily series, totals summary, and per-server shares in a single pass over `count` days.
    public func snapshot(days count: Int, now: Date, calendar: Calendar = .current) -> Snapshot {
        let clamped = max(0, count)
        let today = calendar.startOfDay(for: now)
        var series: [DayPoint] = []
        series.reserveCapacity(clamped)
        var summary = Summary()
        var serverBytes: [String: Int64] = [:]

        for offset in (0..<clamped).reversed() {
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { continue }
            if let day = days[Self.dayKey(for: date, calendar: calendar)] {
                series.append(DayPoint(date: date, tunnel: day.tunnel, direct: day.direct))
                summary.download += day.download
                summary.upload += day.upload
                summary.direct += day.direct
                summary.tunnel += day.tunnel
                for (server, value) in day.servers {
                    serverBytes[server, default: 0] += value
                }
            } else {
                series.append(DayPoint(date: date, tunnel: 0, direct: 0))
            }
        }

        let shares = serverBytes
            .filter { $0.value > 0 }
            .map { ServerShare(serverId: $0.key, bytes: $0.value) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.serverId < $1.serverId }

        return Snapshot(series: series, summary: summary, shares: shares)
    }

    /// The last `count` days ending with today, oldest first; days without traffic are zero.
    public func dailySeries(days count: Int, now: Date, calendar: Calendar = .current) -> [DayPoint] {
        let today = calendar.startOfDay(for: now)
        return (0..<max(0, count)).reversed().compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            let day = days[Self.dayKey(for: date, calendar: calendar)] ?? Day()
            return DayPoint(date: date, tunnel: day.tunnel, direct: day.direct)
        }
    }

    public func summary(days count: Int, now: Date, calendar: Calendar = .current) -> Summary {
        var result = Summary()
        for day in selectedDays(count, now: now, calendar: calendar) {
            result.download += day.download
            result.upload += day.upload
            result.direct += day.direct
            result.tunnel += day.tunnel
        }
        return result
    }

    /// Tunnel bytes per server over the last `count` days, biggest first.
    public func servers(days count: Int, now: Date, calendar: Calendar = .current) -> [ServerShare] {
        var bytes: [String: Int64] = [:]
        for day in selectedDays(count, now: now, calendar: calendar) {
            for (server, value) in day.servers { bytes[server, default: 0] += value }
        }
        return bytes
            .filter { $0.value > 0 }
            .map { ServerShare(serverId: $0.key, bytes: $0.value) }
            .sorted { $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.serverId < $1.serverId }
    }

    // MARK: - Helpers

    public static func dayKey(for date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    private func selectedDays(_ count: Int, now: Date, calendar: Calendar) -> [Day] {
        let today = calendar.startOfDay(for: now)
        return (0..<max(0, count)).compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: today)
                .flatMap { days[Self.dayKey(for: $0, calendar: calendar)] }
        }
    }

    private mutating func prune(now: Date, calendar: Calendar) {
        guard let oldest = calendar.date(byAdding: .day, value: -(Self.retentionDays - 1), to: calendar.startOfDay(for: now))
        else { return }
        let cutoff = Self.dayKey(for: oldest, calendar: calendar)
        days = days.filter { $0.key >= cutoff }
    }

    /// Checks a decoded file: a wrong version, a malformed day key or negative counters make it unusable.
    public var isValid: Bool {
        guard version == Self.currentVersion, days.count <= Self.retentionDays * 2 else { return false }
        for (key, day) in days {
            guard key.count == 10, key.range(of: #"^\d{4}-\d{2}-\d{2}$"#, options: .regularExpression) != nil,
                  day.download >= 0, day.upload >= 0, day.direct >= 0,
                  day.servers.count <= 10_000, day.servers.values.allSatisfy({ $0 >= 0 })
            else { return false }
        }
        return true
    }
}
