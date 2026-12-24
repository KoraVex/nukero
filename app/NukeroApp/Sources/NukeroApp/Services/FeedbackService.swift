import CryptoKit
import Foundation
import Observation

/// Ratings, crash summaries, error digests and anonymous usage statistics (ADR 0009).
///
/// Keeps the local health ledger, decides when to ask for a rating, finds new crash reports of
/// Nukero processes and posts records to the owner's receiver (`FeedbackEndpoint`). Crash and
/// error reports leave the Mac automatically only when the user turned that on; usage statistics only
/// after the user agreed; feedback only when the user presses "Send".
@MainActor
@Observable
public final class FeedbackService {
    public static let shared = FeedbackService()

    public static let autoReportsKey = "feedbackAutoReportsEnabled"
    static let installIdKey = "feedbackInstallId"
    static let ledgerKey = "feedbackHealthLedger"
    static let promptStateKey = "feedbackPromptState"
    static let crashBaselineKey = "feedbackCrashScanBaseline"
    static let handledCrashesKey = "feedbackHandledCrashes"
    static let lastDigestKey = "feedbackLastErrorDigestAt"
    static let usageConsentKey = "usageStatsConsent"
    /// Separate from `installIdKey`, so statistics cannot be joined with feedback and its reply address.
    static let usageIdKey = "usageStatsId"
    static let lastUsageDayKey = "usageStatsLastSentDay"

    public struct Context {
        public var appVersion: String
        public var macOSVersion: String
        public var architecture: String
        public var serverProtocols: [String]
        /// Server names, hosts, SNI and relay IPs: masked as `<server>` before an error is stored.
        public var sensitiveLiterals: [String]

        public init(
            appVersion: String,
            macOSVersion: String,
            architecture: String,
            serverProtocols: [String],
            sensitiveLiterals: [String] = []
        ) {
            self.appVersion = appVersion
            self.macOSVersion = macOSVersion
            self.architecture = architecture
            self.serverProtocols = serverProtocols
            self.sensitiveLiterals = sensitiveLiterals
        }
    }

    public struct PendingCrash: Identifiable, Equatable, Sendable {
        public let id: String
        public let summary: CrashSummary
    }

    public enum SendError: LocalizedError {
        case notConfigured
        case tooLarge
        case rejected(Int)
        case badResponse

        public var errorDescription: String? {
            switch self {
            case .notConfigured: return L("Отправка отзывов ещё не настроена в этой сборке.")
            case .tooLarge: return L("Отчёт слишком большой для отправки.")
            case .rejected(let status) where status == 429: return L("Слишком много отправок, попробуйте позже.")
            case .rejected(let status): return L("Сервер отзывов отклонил запись (%@).", "\(status)")
            case .badResponse: return L("Сервер отзывов ответил непонятно.")
            }
        }
    }

    public private(set) var ledger: HealthLedger
    public private(set) var promptState: FeedbackPromptState
    public private(set) var pendingCrashes: [PendingCrash] = []
    public private(set) var isSending = false
    /// `nil` until the user answers the question on the dashboard.
    public private(set) var usageConsent: Bool?

    @ObservationIgnored public var contextProvider: () -> Context = {
        Context(
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            architecture: "arm64",
            serverProtocols: []
        )
    }
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let crashDirectories: [URL]
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let transport: (URLRequest) async throws -> (Data, URLResponse)
    @ObservationIgnored private var maintenanceTask: Task<Void, Never>?
    @ObservationIgnored private var isScanningCrashes = false
    @ObservationIgnored private let endpoint: () -> URL?

    init(
        defaults: UserDefaults = .standard,
        crashDirectories: [URL] = FeedbackService.defaultCrashDirectories,
        now: @escaping () -> Date = Date.init,
        endpoint: @escaping () -> URL? = { FeedbackEndpoint.url },
        transport: ((URLRequest) async throws -> (Data, URLResponse))? = nil
    ) {
        self.defaults = defaults
        self.crashDirectories = crashDirectories
        self.now = now
        self.endpoint = endpoint
        if let transport {
            self.transport = transport
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 20
            config.timeoutIntervalForResource = 30
            config.httpCookieStorage = nil
            config.urlCache = nil
            let session = URLSession(configuration: config)
            self.transport = { try await session.data(for: $0) }
        }
        self.ledger = Self.decode(HealthLedger.self, defaults.data(forKey: Self.ledgerKey)) ?? HealthLedger(firstSeen: now())
        self.promptState = Self.decode(FeedbackPromptState.self, defaults.data(forKey: Self.promptStateKey)) ?? FeedbackPromptState()
        self.usageConsent = defaults.object(forKey: Self.usageConsentKey) as? Bool
        persistLedger()
    }

    nonisolated static let defaultCrashDirectories: [URL] = [
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DiagnosticReports"),
        URL(fileURLWithPath: "/Library/Logs/DiagnosticReports")
    ]

    public var isConfigured: Bool { endpoint() != nil }

    public var autoReportsEnabled: Bool {
        get { defaults.bool(forKey: Self.autoReportsKey) }
        set { defaults.set(newValue, forKey: Self.autoReportsKey) }
    }

    public var installId: String {
        if let existing = defaults.string(forKey: Self.installIdKey), UUID(uuidString: existing) != nil {
            return existing
        }
        let fresh = UUID().uuidString
        defaults.set(fresh, forKey: Self.installIdKey)
        return fresh
    }

    // MARK: Usage statistics

    public func setUsageConsent(_ granted: Bool) {
        usageConsent = granted
        defaults.set(granted, forKey: Self.usageConsentKey)
        if !granted {
            defaults.removeObject(forKey: Self.usageIdKey)
            defaults.removeObject(forKey: Self.lastUsageDayKey)
        }
    }

    private var usageId: String {
        if let existing = defaults.string(forKey: Self.usageIdKey), UUID(uuidString: existing) != nil {
            return existing
        }
        let fresh = UUID().uuidString
        defaults.set(fresh, forKey: Self.usageIdKey)
        return fresh
    }

    private func makeUsageRecord(id: String) -> FeedbackRecord {
        let context = contextProvider()
        let stats = ledger.usageStats(serverProtocols: context.serverProtocols, now: now())
        return FeedbackRecord(
            kind: .usage,
            eventId: Self.hashedID(id + "usage:" + stats.day),
            installId: id,
            appVersion: context.appVersion,
            macOSVersion: context.macOSVersion,
            summary: "",
            usage: stats
        )
    }

    /// The exact record that would be sent, for the consent card. Creates no identifier before consent.
    public func usagePreview() -> String {
        let id = defaults.string(forKey: Self.usageIdKey) ?? "00000000-0000-0000-0000-000000000000"
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(makeUsageRecord(id: id))).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// At most once a calendar day, and only with consent.
    public func sendUsageIfDue() async {
        guard usageConsent == true, isConfigured else { return }
        let today = HealthLedger.dayKey(now())
        guard defaults.string(forKey: Self.lastUsageDayKey) != today else { return }
        if (try? await post(makeUsageRecord(id: usageId))) != nil, usageConsent == true {
            defaults.set(today, forKey: Self.lastUsageDayKey)
        }
    }

    // MARK: Health ledger

    public func recordProtection(active: Bool, recovering: Bool) {
        var next = ledger
        next.recordState(protected: active, recovering: recovering, at: now())
        guard next != ledger else { return }
        ledger = next
        persistLedger()
    }

    public func recordError(_ message: String) {
        ledger.recordError(Self.mask(message, literals: contextProvider().sensitiveLiterals), at: now())
        persistLedger()
    }

    // MARK: Rating prompt

    public func shouldPromptForRating(isProtectionActive: Bool) -> Bool {
        isConfigured && FeedbackPromptPolicy.shouldPrompt(
            ledger: ledger, state: promptState, isProtectionActive: isProtectionActive, now: now()
        )
    }

    public func postponePrompt() {
        promptState.lastPostponedAt = now()
        persistPromptState()
    }

    public func neverAskAgain() {
        promptState.neverAskAgain = true
        persistPromptState()
    }

    // MARK: Records

    public func summaryText() -> String {
        let context = contextProvider()
        return ledger.summary(
            appVersion: context.appVersion,
            macOSVersion: context.macOSVersion,
            architecture: context.architecture,
            serverProtocols: context.serverProtocols,
            now: now()
        )
    }

    /// Recent app errors as they would be attached to a report.
    public func recentErrorLines(limit: Int = 20) -> [String] {
        let formatter = ISO8601DateFormatter()
        return ledger.errorEntries.suffix(limit).map { "\(formatter.string(from: $0.at)) \($0.message)" }
    }

    public func makeFeedbackRecord(rating: Int, comment: String, replyTo: String, diagnostics: String?) -> FeedbackRecord {
        let context = contextProvider()
        let cleanComment = FeedbackText.sanitize(
            comment.trimmingCharacters(in: .whitespacesAndNewlines), max: FeedbackLimits.commentMax
        )
        return FeedbackRecord(
            kind: .feedback,
            installId: installId,
            appVersion: context.appVersion,
            macOSVersion: context.macOSVersion,
            summary: summaryText(),
            rating: min(5, max(1, rating)),
            comment: cleanComment.isEmpty ? nil : cleanComment,
            replyTo: FeedbackText.normalizedReplyTo(replyTo),
            diagnostics: diagnostics.map { FeedbackText.sanitize($0, max: FeedbackLimits.diagnosticsMax) }
        )
    }

    /// Diagnostics block for a feedback record: the sanitized support report plus recent errors.
    public func diagnosticsAttachment(supportReport: String) -> String {
        let errors = recentErrorLines()
        let errorBlock = errors.isEmpty ? "—" : errors.joined(separator: "\n")
        return supportReport + "\n\n## App errors (recent)\n" + errorBlock
    }

    public func sendFeedback(rating: Int, comment: String, replyTo: String, diagnostics: String?) async throws {
        try await sendFeedback(makeFeedbackRecord(rating: rating, comment: comment, replyTo: replyTo, diagnostics: diagnostics))
    }

    func sendFeedback(_ record: FeedbackRecord) async throws {
        try await post(record)
        promptState.lastRatedAt = now()
        persistPromptState()
    }

    // MARK: Crashes and error digests

    /// Starts periodic crash scans and error digests (every 6 hours, first run shortly after launch).
    public func startMaintenance() {
        guard maintenanceTask == nil else { return }
        maintenanceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30 * 1_000_000_000)
            while !Task.isCancelled {
                await self?.runMaintenance()
                try? await Task.sleep(nanoseconds: 6 * 3600 * 1_000_000_000)
            }
        }
    }

    public func runMaintenance() async {
        await scanForNewCrashesAsync()
        await sendUsageIfDue()
        guard autoReportsEnabled, isConfigured else { return }
        await sendPendingCrashes(requireAutoConsent: true)
        await sendErrorDigestIfDue()
    }

    nonisolated private static func collectCrashes(
        in directories: [URL],
        baseline: Date,
        handled: Set<String>
    ) -> (found: [PendingCrash], invalidNames: [String]) {
        var found: [PendingCrash] = []
        var invalidNames: [String] = []
        let fm = FileManager.default
        for directory in directories {
            guard let names = try? fm.contentsOfDirectory(atPath: directory.path) else { continue }
            for name in names where CrashReportSummarizer.mayBeOwned(fileName: name) && !handled.contains(name) {
                let url = directory.appendingPathComponent(name)
                guard let attrs = try? fm.attributesOfItem(atPath: url.path),
                      let modified = attrs[.modificationDate] as? Date, modified > baseline,
                      let size = attrs[.size] as? Int, size < 8 * 1024 * 1024,
                      let data = try? Data(contentsOf: url) else { continue }
                if let summary = CrashReportSummarizer.summarize(data) {
                    found.append(PendingCrash(id: name, summary: summary))
                } else {
                    invalidNames.append(name)
                }
            }
        }
        return (found, invalidNames)
    }

    /// Finds crash reports of Nukero processes newer than the baseline that were not handled yet.
    /// The first scan only sets the baseline: older crashes are never offered.
    public func scanForNewCrashes() {
        guard let baseline = defaults.object(forKey: Self.crashBaselineKey) as? Date else {
            defaults.set(now(), forKey: Self.crashBaselineKey)
            return
        }
        let handled = Set(defaults.stringArray(forKey: Self.handledCrashesKey) ?? [])
        let result = Self.collectCrashes(in: crashDirectories, baseline: baseline, handled: handled)
        if !result.invalidNames.isEmpty {
            markHandled(result.invalidNames)
        }
        let known = Set(pendingCrashes.map(\.id))
        pendingCrashes.append(contentsOf: result.found.filter { !known.contains($0.id) })
    }

    /// Off-main crash directory scan used by periodic maintenance so disk I/O never stalls the UI.
    public func scanForNewCrashesAsync() async {
        guard !isScanningCrashes else { return }
        guard let baseline = defaults.object(forKey: Self.crashBaselineKey) as? Date else {
            defaults.set(now(), forKey: Self.crashBaselineKey)
            return
        }
        isScanningCrashes = true
        defer { isScanningCrashes = false }
        let handledSnapshot = Set(defaults.stringArray(forKey: Self.handledCrashesKey) ?? [])
        let dirs = crashDirectories
        let result = await Task.detached(priority: .utility) {
            Self.collectCrashes(in: dirs, baseline: baseline, handled: handledSnapshot)
        }.value
        if !result.invalidNames.isEmpty {
            markHandled(result.invalidNames)
        }
        let handledNow = Set(defaults.stringArray(forKey: Self.handledCrashesKey) ?? [])
        let known = Set(pendingCrashes.map(\.id))
        pendingCrashes.append(contentsOf: result.found.filter { !known.contains($0.id) && !handledNow.contains($0.id) })
    }

    /// `requireAutoConsent`: the automatic path re-checks the owner's setting before EVERY request, so
    /// turning reports off while one is in flight stops the rest. The dashboard button (an explicit
    /// user action) sends with `false`.
    private func eventID(_ key: String) -> String {
        Self.hashedID(installId + key)
    }

    private static func hashedID(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public func sendPendingCrashes(requireAutoConsent: Bool = false) async {
        let context = contextProvider()
        for crash in pendingCrashes {
            if requireAutoConsent && !autoReportsEnabled { return }
            let record = FeedbackRecord(
                kind: .crash,
                eventId: eventID("crash:" + crash.id),
                installId: installId,
                appVersion: crash.summary.version.isEmpty ? context.appVersion : crash.summary.version,
                macOSVersion: context.macOSVersion,
                summary: summaryText(),
                crash: crash.summary
            )
            do {
                try await post(record)
                markHandled([crash.id])
                pendingCrashes.removeAll { $0.id == crash.id }
            } catch {
                return // keep the rest for the next run
            }
        }
    }

    public func dismissPendingCrashes() {
        markHandled(pendingCrashes.map(\.id))
        pendingCrashes = []
    }

    func sendErrorDigestIfDue() async {
        let last = defaults.object(forKey: Self.lastDigestKey) as? Date ?? ledger.firstSeen
        guard now().timeIntervalSince(last) >= 24 * 3600 else { return }
        let cutoffKey = "feedbackPendingDigestCutoff"
        let cutoff = defaults.object(forKey: cutoffKey) as? Date ?? now()
        let fresh = ledger.errors(since: last).filter { $0.at <= cutoff }
        guard !fresh.isEmpty else {
            defaults.removeObject(forKey: cutoffKey)
            defaults.set(cutoff, forKey: Self.lastDigestKey)
            return
        }
        let formatter = ISO8601DateFormatter()
        let context = contextProvider()
        let record = FeedbackRecord(
            kind: .errors,
            eventId: eventID("digest:" + String(cutoff.timeIntervalSince1970)),
            installId: installId,
            appVersion: context.appVersion,
            macOSVersion: context.macOSVersion,
            summary: summaryText(),
            errors: fresh.suffix(30).map { "\(formatter.string(from: $0.at)) \($0.message)" }
        )
        guard autoReportsEnabled else { return }
        defaults.set(cutoff, forKey: cutoffKey)
        if (try? await post(record)) != nil {
            defaults.removeObject(forKey: cutoffKey)
            defaults.set(cutoff, forKey: Self.lastDigestKey)
        }
    }

    // MARK: Transport

    func post(_ record: FeedbackRecord) async throws {
        guard let url = endpoint() else { throw SendError.notConfigured }
        let body = try JSONEncoder().encode(record)
        guard body.count <= FeedbackLimits.bodyMax else { throw SendError.tooLarge }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        // text/plain keeps Apps Script from rejecting the body; the receiver parses it as JSON.
        request.setValue("text/plain;charset=utf-8", forHTTPHeaderField: "Content-Type")
        request.setValue("Nukero-Feedback/1", forHTTPHeaderField: "User-Agent")

        isSending = true
        defer { isSending = false }
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200,
              let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SendError.badResponse
        }
        guard reply["ok"] as? Bool == true else {
            throw SendError.rejected(reply["status"] as? Int ?? 0)
        }
    }

    // MARK: Persistence

    private func markHandled(_ names: [String]) {
        var handled = defaults.stringArray(forKey: Self.handledCrashesKey) ?? []
        handled.append(contentsOf: names)
        defaults.set(Array(handled.suffix(200)), forKey: Self.handledCrashesKey)
    }

    private func persistLedger() {
        if let data = try? JSONEncoder().encode(ledger) { defaults.set(data, forKey: Self.ledgerKey) }
    }

    private func persistPromptState() {
        if let data = try? JSONEncoder().encode(promptState) { defaults.set(data, forKey: Self.promptStateKey) }
    }

    /// Replaces each literal (longest first, at least 3 characters, ignoring case) with `<server>`.
    nonisolated static func mask(_ text: String, literals: [String]) -> String {
        let candidates = Set(literals.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
            .filter { $0.count >= 3 }
            .sorted { $0.count > $1.count }
        return candidates.reduce(text) {
            $0.replacingOccurrences(of: $1, with: "<server>", options: .caseInsensitive)
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ data: Data?) -> T? {
        guard let data else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
}
