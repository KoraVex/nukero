import Foundation

/// Severity of one log entry as the Logs viewer shows it.
public enum LogLevel: Int, Comparable, Sendable {
    case debug, info, warning, error

    public static func < (lhs: LogLevel, rhs: LogLevel) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// Known, recurring log messages that get a plain explanation in the viewer.
public enum LogHint: String, Sendable {
    /// sing-box could not reach the local engine port (18088/18089): the engine was restarting or down.
    case engineUnavailable
    /// A site or app closed its connection; sing-box logs it as ERROR but nothing is wrong.
    case connectionClosed
    /// A DNS lookup failed.
    case dnsFailed
    /// The remote side did not answer in time.
    case timeout
    /// AmneziaWG got no handshake reply and moved to a new UDP port.
    case awgRebind
    /// Harmless `pfctl` chatter (no ALTQ in the macOS kernel, "no changes").
    case pfNoise
    /// NetWatch re-checked protection after the Mac woke up.
    case wake
    /// NetWatch re-applied rules after the network changed.
    case networkChange
    /// An upstream engine could not start.
    case engineFailedStart
    /// An upstream engine started (Xray tags this line as a warning).
    case engineStarted
    /// The VPN server could not reach the requested site (SOCKS5 reply code ≠ 0).
    case serverRejected
}

/// One line (or a run of folded identical lines) of a daemon log.
public struct LogEntry: Identifiable, Equatable, Sendable {
    /// Index of the newest original line in the source text, stable across filtering.
    public let id: Int
    public let date: Date?
    /// Time of the oldest folded line when `repeatCount > 1`.
    public let firstDate: Date?
    public let level: LogLevel
    /// Message without timestamp, level and connection id.
    public let message: String
    /// The original lines (ANSI stripped), oldest first.
    public let rawLines: [String]
    public let hint: LogHint?

    public var repeatCount: Int { rawLines.count }
}

/// Parsed view of a log source.
public struct ParsedLog: Equatable, Sendable {
    /// Entries oldest first.
    public let entries: [LogEntry]
    /// The backend said the file is missing, empty or unreadable; the text explains why.
    public let unavailableReason: String?
    public let errorCount: Int
    public let warningCount: Int
    public let lineCount: Int
    public let lastDate: Date?

    public init(entries: [LogEntry], unavailableReason: String?) {
        self.entries = entries
        self.unavailableReason = unavailableReason
        var errors = 0
        var warnings = 0
        var lines = 0
        var latest: Date? = nil
        for entry in entries {
            let count = entry.repeatCount
            lines += count
            if entry.level == .error { errors += count }
            else if entry.level == .warning { warnings += count }
            if let d = entry.date, latest == nil || d > latest! {
                latest = d
            }
        }
        self.errorCount = errors
        self.warningCount = warnings
        self.lineCount = lines
        self.lastDate = latest
    }

    public static let empty = ParsedLog(entries: [], unavailableReason: nil)
}

public enum LogLevelFilter: String, CaseIterable, Sendable {
    case all, errors, warnings

    func accepts(_ level: LogLevel) -> Bool {
        switch self {
        case .all: return true
        case .errors: return level == .error
        case .warnings: return level == .warning
        }
    }
}

/// Turns the tails returned by `nukero logs --json` into structured entries.
/// Understands the formats of sing-box, Xray, Go `log` (AmneziaWG), NetWatch (UTC ISO-8601) and the PF boot script.
public enum LogParser {
    private struct Pattern {
        let regex: NSRegularExpression
        let parseDate: (String) -> Date?
        /// Capture group of the level, if the format has one.
        let levelGroup: Int?
        let messageGroup: Int
    }

    private static func posix(_ format: String, timeZone: TimeZone? = nil) -> DateFormatter {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = format
        f.timeZone = timeZone ?? .current
        return f
    }

    private static let singboxDate = posix("xx yyyy-MM-dd HH:mm:ss")
    private static let slashDate = posix("yyyy/MM/dd HH:mm:ss")
    private static let dashDate = posix("yyyy-MM-dd HH:mm:ss")
    private static let isoDate = posix("yyyy-MM-dd'T'HH:mm:ss'Z'", timeZone: TimeZone(secondsFromGMT: 0))

    private static func re(_ p: String) -> NSRegularExpression {
        // Patterns are literals; a failure here is a programming error caught by the tests.
        (try? NSRegularExpression(pattern: p)) ?? NSRegularExpression()
    }

    private static let patterns: [Pattern] = [
        // sing-box: `+0300 2026-12-16 22:28:31 ERROR [309266866 2ms] connection: …`
        Pattern(
            regex: re(#"^([+-]\d{4} \d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}) (TRACE|DEBUG|INFO|WARN|ERROR|FATAL|PANIC) (?:\[[^\]]*\] )?(.*)$"#),
            parseDate: { singboxDate.date(from: $0) }, levelGroup: 2, messageGroup: 3
        ),
        // Xray: `2026/12/16 19:35:37.606019 [Warning] core: …`
        Pattern(
            regex: re(#"^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2})(?:\.\d+)? \[(Debug|Info|Warning|Error)\] (.*)$"#),
            parseDate: { slashDate.date(from: $0) }, levelGroup: 2, messageGroup: 3
        ),
        // Go `log` (AmneziaWG): `2026/12/16 05:45:29 awg: …`
        Pattern(
            regex: re(#"^(\d{4}/\d{2}/\d{2} \d{2}:\d{2}:\d{2})(?:\.\d+)? (.*)$"#),
            parseDate: { slashDate.date(from: $0) }, levelGroup: nil, messageGroup: 2
        ),
        // NetWatch (UTC): `[2026-12-15T21:28:36Z] …`
        Pattern(
            regex: re(#"^\[(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z)\] (.*)$"#),
            parseDate: { isoDate.date(from: $0) }, levelGroup: nil, messageGroup: 2
        ),
        // PF boot script (local time): `[2026-12-17 00:32:55] …`
        Pattern(
            regex: re(#"^\[(\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2})\] (.*)$"#),
            parseDate: { dashDate.date(from: $0) }, levelGroup: nil, messageGroup: 2
        ),
    ]

    private static let errorWords = re(#"(?i)\b(error|fatal|panic|failed|failure|denied|leak)\b"#)
    private static let warningWords = re(#"(?i)\b(warn|warning)\b"#)
    private static let ansi = re(#"\x{1B}\[[0-9;?]*[ -/]*[@-~]"#)
    private static let parseLock = NSLock()

    public static func parse(_ raw: String) -> ParsedLog {
        parseLock.lock()
        defer { parseLock.unlock() }
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return ParsedLog(entries: [], unavailableReason: "")
        }
        // `LogTailer` answers with one parenthesized line instead of log text when the file is
        // missing, empty or unreadable («(Файл не найден: …)», «(Лог пуст)», «(Ошибка чтения …: errno N)»).
        if !text.contains("\n"), text.hasPrefix("("), text.hasSuffix(")") {
            return ParsedLog(entries: [], unavailableReason: text)
        }

        var entries: [LogEntry] = []
        let lines = text.components(separatedBy: .newlines)
        for (index, rawLine) in lines.enumerated() {
            let line = stripANSI(rawLine).trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parsed = parseLine(line)
            let entry = LogEntry(
                id: index, date: parsed.date, firstDate: parsed.date, level: parsed.level,
                message: parsed.message, rawLines: [line], hint: parsed.hint
            )
            if let last = entries.last, canFold(last, entry) {
                entries[entries.count - 1] = LogEntry(
                    id: entry.id, date: entry.date ?? last.date, firstDate: last.firstDate ?? entry.date,
                    level: entry.level, message: entry.message,
                    rawLines: last.rawLines + entry.rawLines, hint: entry.hint
                )
            } else {
                entries.append(entry)
            }
        }
        return ParsedLog(entries: entries, unavailableReason: nil)
    }

    /// Consecutive lines fold when they say the same thing: an identical message, or the same known hint
    /// (sing-box repeats «engine unavailable» once per connection with a different address each time).
    static func canFold(_ a: LogEntry, _ b: LogEntry) -> Bool {
        guard a.level == b.level else { return false }
        if a.message == b.message { return true }
        if let ha = a.hint, ha == b.hint { return true }
        return false
    }

    static func parseLine(_ line: String) -> (date: Date?, level: LogLevel, message: String, hint: LogHint?) {
        let ns = line as NSString
        let range = NSRange(location: 0, length: ns.length)
        var date: Date?
        var tagged: LogLevel?
        var message = line
        for pattern in patterns {
            guard let m = pattern.regex.firstMatch(in: line, range: range) else { continue }
            date = pattern.parseDate(ns.substring(with: m.range(at: 1)))
            if let g = pattern.levelGroup {
                tagged = level(fromTag: ns.substring(with: m.range(at: g)))
            }
            message = ns.substring(with: m.range(at: pattern.messageGroup))
            break
        }
        var level = tagged ?? guessLevel(message)
        let hint = hint(for: message)
        if let hint {
            switch hint {
            case .connectionClosed: level = .info
            case .pfNoise: level = .debug
            case .awgRebind: level = max(level, .warning)
            case .engineFailedStart: level = .error
            case .engineStarted: level = .info
            case .wake, .networkChange: level = .info
            case .engineUnavailable, .dnsFailed, .timeout, .serverRejected: break
            }
        }
        return (date, level, message, hint)
    }

    static func level(fromTag tag: String) -> LogLevel {
        switch tag.uppercased() {
        case "ERROR", "FATAL", "PANIC": return .error
        case "WARN", "WARNING": return .warning
        case "DEBUG", "TRACE": return .debug
        default: return .info
        }
    }

    static func guessLevel(_ message: String) -> LogLevel {
        let range = NSRange(location: 0, length: (message as NSString).length)
        if errorWords.firstMatch(in: message, range: range) != nil { return .error }
        if warningWords.firstMatch(in: message, range: range) != nil { return .warning }
        return .info
    }

    static func hint(for message: String) -> LogHint? {
        let m = message.lowercased()
        if m.contains("failed to start") { return .engineFailedStart }
        if (m.contains("127.0.0.1:18088") || m.contains("127.0.0.1:18089")) && m.contains("connection refused") {
            return .engineUnavailable
        }
        if m.contains("connection download closed") || m.contains("connection upload closed") {
            let benign = ["endpoint is not connected", "endpoint not connected", "connection reset by peer", "broken pipe",
                          "use of closed network connection", "operation was canceled", "context canceled", "eof"]
            if benign.contains(where: m.contains) { return .connectionClosed }
        }
        if m.contains("open connection to") && (m.contains("context canceled") || m.contains("operation was canceled")) {
            return .connectionClosed
        }
        if m.contains("socks5: request rejected") { return .serverRejected }
        if m.hasPrefix("core: xray") && m.hasSuffix(" started") { return .engineStarted }
        if m.contains("exchange failed for") || m.contains("process dns packet") || m.contains("lookup ") && m.contains("no such host") {
            return .dnsFailed
        }
        if m.contains("i/o timeout") || m.contains("deadline exceeded") { return .timeout }
        if m.contains("socket rebound") { return .awgRebind }
        if m.contains("no altq support") || m.contains("altq related functions disabled") || m == "no changes." {
            return .pfNoise
        }
        if m.contains("headless sync (wake") { return .wake }
        if m.contains("headless sync (network-change") { return .networkChange }
        return nil
    }

    static func stripANSI(_ text: String) -> String {
        guard text.contains("\u{001B}") else { return text }
        return ansi.stringByReplacingMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length), withTemplate: "")
    }

    /// Entries to show, newest first.
    public static func visible(_ log: ParsedLog, level: LogLevelFilter, query: String) -> [LogEntry] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return log.entries.reversed().filter { entry in
            guard level.accepts(entry.level) else { return false }
            guard !q.isEmpty else { return true }
            return entry.rawLines.contains { $0.localizedCaseInsensitiveContains(q) }
        }
    }

    /// Plain text of the shown entries in chronological order, every folded line included.
    public static func plainText(_ visibleNewestFirst: [LogEntry]) -> String {
        visibleNewestFirst.reversed().flatMap(\.rawLines).joined(separator: "\n")
    }
}
