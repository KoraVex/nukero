import Foundation
import NukeroSchema

// Feedback, crash summaries and health counters (ADR 0009). Pure values: no UI, no I/O.

/// The only receiver the app may talk to: an owner's Google Apps Script web app.
public enum FeedbackEndpoint {
    /// The owner's deployment of `services/feedback/Code.gs` (see its README). Not a secret: the
    /// receiver rate-limits. Empty would mean "sending is not configured".
    public static let configuredURLString = "https://script.google.com/macros/s/AKfycbx-3qC4Wvc8o5M0LT_Y6CkIdxNEVZyR3s3OjhwiICSlQaJir8z-Pcea129G6EF1I7s3/exec"

    /// Accepts only `https://script.google.com/macros/s/<id>/exec` so a tampered default can
    /// never send reports anywhere else.
    public static func validatedURL(_ raw: String) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let components = URLComponents(string: trimmed),
              components.scheme == "https",
              components.host == "script.google.com",
              components.port == nil,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        let parts = components.path.split(separator: "/", omittingEmptySubsequences: false)
        // "", "macros", "s", "<id>", "exec"
        guard parts.count == 5, parts[0].isEmpty, parts[1] == "macros", parts[2] == "s", parts[4] == "exec" else {
            return nil
        }
        let id = parts[3]
        guard (20...200).contains(id.count),
              id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }) else {
            return nil
        }
        return components.url
    }

    public static var url: URL? { validatedURL(configuredURLString) }
}

public enum FeedbackKind: String, Codable, Sendable {
    case feedback
    case crash
    case errors
    case usage
}

/// Anonymous daily counters, sent only after the user agreed. No free text, names or addresses.
public struct UsageStats: Codable, Equatable, Sendable {
    public var day: String
    public var daysSinceFirstLaunch: Int
    public var protectedYesterday: Bool
    public var protectedDays7: Int
    public var protectedDays30: Int
    public var protocols: [String]
    public var recoveries30: Int
    public var errors30: Int
}

/// Crash essentials taken from a system `.ips` report; never paths, host or user names.
public struct CrashSummary: Codable, Equatable, Sendable {
    public var process: String
    public var version: String
    public var crashedAt: String
    public var exception: String
    public var frames: [String]
}

/// One JSON record posted to the receiver (`schema` 1, see `services/feedback/Code.gs`).
public struct FeedbackRecord: Codable, Equatable, Sendable {
    public var schema: Int = 1
    public var kind: FeedbackKind
    public var eventId = UUID().uuidString.lowercased().replacingOccurrences(of: "-", with: "")
    public var installId: String
    public var appVersion: String
    public var macOSVersion: String
    public var summary: String
    public var rating: Int?
    public var comment: String?
    public var replyTo: String?
    public var diagnostics: String?
    public var crash: CrashSummary?
    public var errors: [String]?
    public var usage: UsageStats?
}

public enum FeedbackLimits {
    public static let commentMax = 4000
    public static let replyToMax = 200
    public static let diagnosticsMax = 40_000
    public static let errorEntryMax = 300
    public static let crashFramesMax = 20
    public static let bodyMax = 60 * 1024
}

/// Last-line sanitiser for anything leaving the Mac: secrets, home paths, length.
public enum FeedbackText {
    private static let homePathRegex = try? NSRegularExpression(pattern: #"/Users/[^/\s"']+"#)

    public static func sanitize(_ text: String, max: Int) -> String {
        var output = PublicIPMasker.mask(SecretRedactor.redact(text))
        if let homePathRegex {
            let range = NSRange(output.startIndex..., in: output)
            output = homePathRegex.stringByReplacingMatches(in: output, range: range, withTemplate: "~")
        }
        if output.count > max {
            output = String(output.prefix(max))
        }
        return output
    }

    /// A reply address is optional; anything that does not look like one is dropped.
    public static func normalizedReplyTo(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= FeedbackLimits.replyToMax,
              trimmed.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil else {
            return nil
        }
        return trimmed
    }
}

// MARK: - Health ledger

/// Per-day counters kept on this Mac for the last 30 days.
public struct HealthDay: Codable, Equatable, Sendable {
    public var protected: Bool = false
    public var recoveringEpisodes: Int = 0
    public var recoveringSeconds: Int = 0
    public var errors: Int = 0
}

public struct HealthErrorEntry: Codable, Equatable, Sendable {
    public var at: Date
    public var message: String
}

/// Local health history: protection days, tunnel-recovery episodes and app errors.
/// No domains, addresses or server names are ever stored here.
public struct HealthLedger: Codable, Equatable, Sendable {
    public static let keepDays = 30
    public static let keepErrors = 50

    public var firstSeen: Date
    public var days: [String: HealthDay] = [:]
    public var errorEntries: [HealthErrorEntry] = []
    public var recoveringSince: Date?
    public var lastProblemAt: Date?

    public init(firstSeen: Date) {
        self.firstSeen = firstSeen
    }

    public static func dayKey(_ date: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public mutating func recordState(protected: Bool, recovering: Bool, at now: Date, calendar: Calendar = .current) {
        let key = Self.dayKey(now, calendar: calendar)
        var day = days[key] ?? HealthDay()
        if protected { day.protected = true }
        if recovering {
            if recoveringSince == nil {
                recoveringSince = now
                day.recoveringEpisodes += 1
                lastProblemAt = now
            }
        } else if let since = recoveringSince {
            day.recoveringSeconds += max(0, Int(now.timeIntervalSince(since)))
            recoveringSince = nil
        }
        days[key] = day
        prune(now: now, calendar: calendar)
    }

    public mutating func recordError(_ message: String, at now: Date, calendar: Calendar = .current) {
        let key = Self.dayKey(now, calendar: calendar)
        var day = days[key] ?? HealthDay()
        day.errors += 1
        days[key] = day
        lastProblemAt = now
        let clean = FeedbackText.sanitize(message, max: FeedbackLimits.errorEntryMax)
        errorEntries.append(HealthErrorEntry(at: now, message: clean))
        if errorEntries.count > Self.keepErrors {
            errorEntries.removeFirst(errorEntries.count - Self.keepErrors)
        }
        prune(now: now, calendar: calendar)
    }

    /// Days with protection on within the last `window` days (today included).
    public func protectedDays(window: Int, now: Date, calendar: Calendar = .current) -> Int {
        (0..<window).reduce(0) { count, offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: now) else { return count }
            return count + (days[Self.dayKey(date, calendar: calendar)]?.protected == true ? 1 : 0)
        }
    }

    public func errors(since date: Date) -> [HealthErrorEntry] {
        errorEntries.filter { $0.at > date }
    }

    private mutating func prune(now: Date, calendar: Calendar) {
        guard let cutoff = calendar.date(byAdding: .day, value: -Self.keepDays, to: now) else { return }
        let cutoffKey = Self.dayKey(cutoff, calendar: calendar)
        days = days.filter { $0.key > cutoffKey }
        errorEntries.removeAll { $0.at < cutoff }
    }

    public func usageStats(serverProtocols: [String], now: Date, calendar: Calendar = .current) -> UsageStats {
        let yesterday = calendar.date(byAdding: .day, value: -1, to: now) ?? now
        return UsageStats(
            day: Self.dayKey(now, calendar: calendar),
            daysSinceFirstLaunch: max(0, calendar.dateComponents([.day], from: firstSeen, to: now).day ?? 0),
            protectedYesterday: days[Self.dayKey(yesterday, calendar: calendar)]?.protected == true,
            protectedDays7: protectedDays(window: 7, now: now, calendar: calendar),
            protectedDays30: protectedDays(window: 30, now: now, calendar: calendar),
            protocols: Set(serverProtocols.map { $0.lowercased() }).sorted(),
            recoveries30: days.values.reduce(0) { $0 + $1.recoveringEpisodes },
            errors30: days.values.reduce(0) { $0 + $1.errors }
        )
    }

    /// Plain-text summary attached to every record. Counters only.
    public func summary(
        appVersion: String,
        macOSVersion: String,
        architecture: String,
        serverProtocols: [String],
        now: Date,
        calendar: Calendar = .current
    ) -> String {
        let total = days.values.reduce(into: HealthDay()) { acc, day in
            acc.recoveringEpisodes += day.recoveringEpisodes
            acc.recoveringSeconds += day.recoveringSeconds
            acc.errors += day.errors
        }
        var protocolCounts: [String: Int] = [:]
        for proto in serverProtocols { protocolCounts[proto.lowercased(), default: 0] += 1 }
        let protocols = protocolCounts.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ", ")
        let usageDays = max(0, calendar.dateComponents([.day], from: firstSeen, to: now).day ?? 0)
        return [
            "app: \(appVersion)",
            "macOS: \(macOSVersion)",
            "arch: \(architecture)",
            "servers: \(serverProtocols.count)\(protocols.isEmpty ? "" : " (\(protocols))")",
            "days since first launch: \(usageDays)",
            "protected days (30d): \(protectedDays(window: 30, now: now, calendar: calendar))",
            "tunnel recovery episodes (30d): \(total.recoveringEpisodes), total \(total.recoveringSeconds) s",
            "app errors (30d): \(total.errors)"
        ].joined(separator: "\n")
    }
}

// MARK: - Rating prompt

public struct FeedbackPromptState: Codable, Equatable, Sendable {
    public var lastRatedAt: Date?
    public var lastPostponedAt: Date?
    public var neverAskAgain: Bool = false

    public init(lastRatedAt: Date? = nil, lastPostponedAt: Date? = nil, neverAskAgain: Bool = false) {
        self.lastRatedAt = lastRatedAt
        self.lastPostponedAt = lastPostponedAt
        self.neverAskAgain = neverAskAgain
    }
}

/// When to ask for a rating: only after calm, protected use and never right after a problem.
public enum FeedbackPromptPolicy {
    public static let minDaysSinceFirstSeen = 7
    public static let minProtectedDays = 3
    public static let protectedWindowDays = 14
    public static let quietHoursAfterProblem: TimeInterval = 24 * 3600
    public static let ratedCooldown: TimeInterval = 120 * 24 * 3600
    public static let postponeCooldown: TimeInterval = 30 * 24 * 3600

    public static func shouldPrompt(
        ledger: HealthLedger,
        state: FeedbackPromptState,
        isProtectionActive: Bool,
        now: Date,
        calendar: Calendar = .current
    ) -> Bool {
        guard !state.neverAskAgain, isProtectionActive, ledger.recoveringSince == nil else { return false }
        if let rated = state.lastRatedAt, now.timeIntervalSince(rated) < ratedCooldown { return false }
        if let postponed = state.lastPostponedAt, now.timeIntervalSince(postponed) < postponeCooldown { return false }
        if let problem = ledger.lastProblemAt, now.timeIntervalSince(problem) < quietHoursAfterProblem { return false }
        guard now.timeIntervalSince(ledger.firstSeen) >= Double(minDaysSinceFirstSeen) * 24 * 3600 else { return false }
        return ledger.protectedDays(window: protectedWindowDays, now: now, calendar: calendar) >= minProtectedDays
    }
}
