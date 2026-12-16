import Foundation
import NukeroSchema

/// Which way an app's or a site's traffic currently goes.
public enum TrafficRouteKind: String, Sendable, Equatable {
    case proxy
    case direct
    case mixed

    public static func of(_ flags: [Bool]) -> TrafficRouteKind {
        let anyProxy = flags.contains(true)
        let anyDirect = flags.contains(false)
        if anyProxy && anyDirect { return .mixed }
        return anyDirect ? .direct : .proxy
    }
}

/// One program on the Traffic Monitor page, with the sites it talks to.
public struct AppTrafficGroup: Identifiable, Sendable {
    /// Canonical process path (the outer `.app` bundle), or `name:<process>` without a path.
    public let id: String
    public let name: String
    /// Plain-language note for system services («системная служба WebKit»), nil for ordinary apps.
    public let note: String?
    public let processPath: String?
    public let isSystem: Bool
    public let sites: [GroupedTrafficEntry]
    public let route: TrafficRouteKind
    public let connectionCount: Int
    public let totalDownload: Int64
    public let totalUpload: Int64

    public var connectionIds: [String] { sites.flatMap(\.connectionIds) }
}

/// Human names for macOS helpers that show up as raw process names.
public struct TrafficProcessName: Equatable, Sendable {
    public let name: String
    public let note: String?
    public let isSystem: Bool

    /// Known system processes, keyed by executable name.
    private static func known(_ executable: String) -> (name: String, note: String)? {
        let service = L("системная служба")
        switch executable {
        case "com.apple.WebKit.Networking": return (L("Веб-страницы (Safari и др.)"), L("системная служба WebKit"))
        case "mDNSResponder": return (L("Системный DNS"), service)
        case "nsurlsessiond": return (L("Фоновые загрузки macOS"), service)
        case "apsd": return (L("Уведомления Apple"), service)
        case "cloudd", "bird": return ("iCloud", service)
        case "softwareupdated": return (L("Обновления macOS"), service)
        case "trustd": return (L("Проверка сертификатов"), service)
        case "timed": return (L("Синхронизация времени"), service)
        case "identityservicesd": return ("iMessage, FaceTime", service)
        case "akd": return ("Apple ID", service)
        default: return nil
        }
    }

    /// sing-box appends the owning user to system process paths: `/usr/libexec/syspolicyd (root)`.
    public static func cleanPath(_ path: String?) -> String? {
        guard var path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else { return nil }
        if path.hasSuffix(")"), let open = path.range(of: " (", options: .backwards),
           !path[open.upperBound...].contains("/") {
            path = String(path[..<open.lowerBound])
        }
        return path.isEmpty ? nil : path
    }

    public static func resolve(processPath: String?, fallbackName: String) -> TrafficProcessName {
        guard let path = cleanPath(processPath) else {
            return TrafficProcessName(name: cleanPath(fallbackName) ?? fallbackName, note: nil, isSystem: false)
        }
        let target = RulesStore.canonicalProcessTarget(from: path)
        let executable = (path as NSString).lastPathComponent
        let isSystem = path.hasPrefix("/System/") || path.hasPrefix("/usr/") || path.hasPrefix("/Library/Apple/")
            || (path.hasPrefix("/sbin/") || path.hasPrefix("/bin/"))
        if let known = known(executable) {
            return TrafficProcessName(name: known.name, note: known.note, isSystem: true)
        }
        if target.path.lowercased().hasSuffix(".app") {
            return TrafficProcessName(name: target.name, note: nil, isSystem: isSystem)
        }
        return TrafficProcessName(name: target.name, note: isSystem ? L("системная служба") : nil, isSystem: isSystem)
    }
}

public enum TrafficAppGrouping {
    /// Folds site entries into one group per program, biggest traffic first.
    public static func groups(from entries: [GroupedTrafficEntry]) -> [AppTrafficGroup] {
        var order: [String] = []
        var buckets: [String: [GroupedTrafficEntry]] = [:]
        for entry in entries {
            let key = key(processPath: entry.processPath, processName: entry.processName)
            if buckets[key] == nil { order.append(key) }
            buckets[key, default: []].append(entry)
        }
        return order.compactMap { key -> AppTrafficGroup? in
            guard let sites = buckets[key], let first = sites.first else { return nil }
            let resolved = TrafficProcessName.resolve(processPath: first.processPath, fallbackName: first.processName)
            let sorted = sites.sorted { ($0.totalDownload + $0.totalUpload) > ($1.totalDownload + $1.totalUpload) }
            return AppTrafficGroup(
                id: key,
                name: resolved.name,
                note: resolved.note,
                processPath: TrafficProcessName.cleanPath(first.processPath),
                isSystem: resolved.isSystem,
                sites: sorted,
                route: TrafficRouteKind.of(sites.map(\.isProxy)),
                connectionCount: sites.reduce(0) { $0 + $1.connectionCount },
                totalDownload: sites.reduce(Int64(0)) { $0 + $1.totalDownload },
                totalUpload: sites.reduce(Int64(0)) { $0 + $1.totalUpload }
            )
        }
        .sorted { ($0.totalDownload + $0.totalUpload) > ($1.totalDownload + $1.totalUpload) }
    }

    public static func key(processPath: String?, processName: String) -> String {
        if let path = TrafficProcessName.cleanPath(processPath) {
            return RulesStore.canonicalProcessTarget(from: path).path
        }
        return "name:\(processName)"
    }

    /// Cumulative bytes per program in one snapshot, for `TrafficRateTracker`.
    public static func totals(of connections: [ClashConnection]) -> [String: TrafficRateTracker.Totals] {
        var result: [String: TrafficRateTracker.Totals] = [:]
        for conn in connections {
            let key = key(processPath: conn.metadata.processPath, processName: conn.processName)
            result[key, default: .init(down: 0, up: 0)].down += conn.download
            result[key, default: .init(down: 0, up: 0)].up += conn.upload
        }
        return result
    }
}

/// Per-program speed from successive cumulative snapshots, with a short history for sparklines.
public struct TrafficRateTracker: Sendable {
    public struct Totals: Equatable, Sendable {
        public var down: Int64
        public var up: Int64
        public init(down: Int64, up: Int64) { self.down = down; self.up = up }
    }

    public struct Rate: Equatable, Sendable {
        public var down: Int64
        public var up: Int64
    }

    public static let historyLength = 30

    public private(set) var rates: [String: Rate] = [:]
    /// Download speed samples, oldest first, at most `historyLength`.
    public private(set) var history: [String: [Int64]] = [:]
    private var last: [String: Totals] = [:]
    private var lastTime: Date? = nil

    public init() {}

    public mutating func record(_ totals: [String: Totals], at time: Date) {
        defer {
            last = totals
            lastTime = time
        }
        guard let previousTime = lastTime else { return }
        let seconds = time.timeIntervalSince(previousTime)
        guard seconds > 0.05 else { return }

        var nextRates: [String: Rate] = [:]
        for key in Set(totals.keys).union(history.keys) {
            let now = totals[key] ?? Totals(down: 0, up: 0)
            let before = last[key] ?? now
            // Closed connections drop out of the snapshot, so a total can shrink: never report a negative speed.
            let down = Int64(Double(max(0, now.down - before.down)) / seconds)
            let up = Int64(Double(max(0, now.up - before.up)) / seconds)
            nextRates[key] = Rate(down: down, up: up)

            var samples = history[key] ?? []
            samples.append(down)
            if samples.count > Self.historyLength { samples.removeFirst(samples.count - Self.historyLength) }
            if totals[key] == nil && samples.allSatisfy({ $0 == 0 }) {
                history[key] = nil
                nextRates[key] = nil
            } else {
                history[key] = samples
            }
        }
        rates = nextRates
    }
}

/// Why a connection went the way it did, in words an ordinary user understands.
public enum TrafficRouteReason: Equatable, Sendable {
    case userSite(String)
    case userApp(String)
    case preset(String)
    case site(String)
    case catchAll(isProxy: Bool)
    case localNetwork
    case ipRule
    case unknown(String)

    public var text: String {
        switch self {
        case .userSite(let domain): return L("Ваш сайт: %@", domain)
        case .userApp(let name): return L("Правило приложения: %@", name)
        case .preset(let name): return L("Набор «%@»", name)
        case .site(let domain): return L("Правило для сайта: %@", domain)
        case .catchAll(let isProxy): return isProxy ? L("Остальное идёт через туннель") : L("Остальное идёт напрямую")
        case .localNetwork: return L("Локальная сеть")
        case .ipRule: return L("Правило для IP-адреса")
        case .unknown(let raw): return raw
        }
    }

    /// Reads sing-box's `rule` string (`domain_suffix=x => route(tag)`, `process_path_regex=…`, `rule_set=…`, `final`).
    public static func explain(rule: String?, host: String, isProxy: Bool, userDomains: [String]) -> TrafficRouteReason {
        let raw = (rule ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let matcher = raw.components(separatedBy: " => ").first ?? raw
        if matcher.isEmpty || matcher == "final" { return .catchAll(isProxy: isProxy) }

        guard let eq = matcher.firstIndex(of: "=") else {
            if matcher.contains("ip_is_private") { return .localNetwork }
            return .unknown(matcher)
        }
        let field = String(matcher[..<eq])
        let value = String(matcher[matcher.index(after: eq)...])

        if field.hasPrefix("process_path") || field.hasPrefix("process_name") {
            return .userApp(appName(fromPattern: value) ?? value)
        }
        if field == "rule_set" {
            if value.contains("ads") { return .preset(L("Блокировка рекламы")) }
            if value.contains("-ru") { return .preset(L("Сервисы РФ напрямую")) }
            return .unknown(matcher)
        }
        if field == "ip_is_private" { return .localNetwork }
        if field.hasPrefix("ip_cidr") { return .ipRule }
        if field.hasPrefix("domain") {
            let candidates = value
                .trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
                .split(whereSeparator: { $0 == " " || $0 == "," })
                .map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() }
                .filter { !$0.isEmpty }
            let lowered = host.lowercased()
            let hit = candidates
                .filter { lowered == $0 || lowered.hasSuffix("." + $0) }
                .max(by: { $0.count < $1.count }) ?? candidates.first
            guard let domain = hit else { return .unknown(matcher) }
            let user = Set(userDomains.map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() })
            if user.contains(domain) { return .userSite(domain) }
            if RoutingDefaults.aiProxyDomains.contains(where: { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == domain }) {
                return .preset(L("AI-сервисы через туннель"))
            }
            if RoutingDefaults.ruDirectDomains.contains(where: { $0.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased() == domain }) {
                return .preset(L("Сервисы РФ напрямую"))
            }
            return .site(domain)
        }
        return .unknown(matcher)
    }

    /// `^/Applications/ChatGPT\.app/.*` → `ChatGPT`.
    static func appName(fromPattern pattern: String) -> String? {
        let unescaped = pattern.replacingOccurrences(of: "\\", with: "")
        guard let range = unescaped.range(of: ".app") else {
            let last = (unescaped as NSString).lastPathComponent
            return last.isEmpty ? nil : last
        }
        let prefix = unescaped[..<range.lowerBound]
        let name = prefix.split(separator: "/").last.map(String.init)
        return name?.isEmpty == false ? name : nil
    }
}
