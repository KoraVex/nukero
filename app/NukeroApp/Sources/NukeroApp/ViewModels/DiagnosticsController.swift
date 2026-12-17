import Foundation
import Observation
import AppKit
import UniformTypeIdentifiers

@MainActor
@Observable
public final class DiagnosticsController {
    public var auditReport: AuditReport? = nil
    /// The last finished audit, kept across launches so the Overview can say «2 ч назад · 16 из 16».
    public private(set) var lastAudit: AuditSummary? = AuditSummary.load()
    public var isRunningAudit: Bool = false
    public var diagnosticsSnapshot: DiagnosticsLogsSnapshot? = nil
    public var isLoadingDiagnostics: Bool = false
    /// Why the last log refresh failed; cleared by the next successful one. Shown inline in the Logs tab.
    public var diagnosticsLoadError: String? = nil
    public var isAcquiringReference: Bool = false

    public struct StateSnapshot {
        public let isProtectionActive: Bool
        public let status: SystemStatus
        public let activeServerName: String?
        public let servers: [ServerProfile]
        public let transportKind: String

        public init(
            isProtectionActive: Bool,
            status: SystemStatus,
            activeServerName: String?,
            servers: [ServerProfile] = [],
            transportKind: String = "sudoCLI"
        ) {
            self.isProtectionActive = isProtectionActive
            self.status = status
            self.activeServerName = activeServerName
            self.servers = servers
            self.transportKind = transportKind
        }
    }

    private let service: NukeroService
    private let onToast: (String, Bool) -> Void
    private let onNeedStateSnapshot: () -> StateSnapshot

    public init(
        service: NukeroService = .shared,
        onToast: @escaping (String, Bool) -> Void,
        onNeedStateSnapshot: @escaping () -> StateSnapshot
    ) {
        self.service = service
        self.onToast = onToast
        self.onNeedStateSnapshot = onNeedStateSnapshot
    }

    public func runSecurityAudit() async {
        guard !isRunningAudit else { return }
        isRunningAudit = true
        auditReport = nil

        do {
            let report = try await service.runAudit()
            self.auditReport = report
            let summary = AuditSummary(date: Date(), passed: report.passed, passedCount: report.passedCount, total: report.total,
                                       verdict: AuditPresentation.verdict(for: report),
                                       groups: AuditPresentation.digest(for: report))
            summary.save()
            self.lastAudit = summary
            if report.passed {
                onToast(L("Все проверки пройдены: Утечек нет!"), false)
            } else if report.failedCount > 0 {
                onToast(L("Обнаружены критические ошибки/утечки (%@)", "\(report.failedCount)"), true)
            } else {
                onToast(L("Аудит: %@ PASS, %@ DEGRADED, %@ UNKNOWN", "\(report.passedCount)", "\(report.degradedCount)", "\(report.unknownCount)"), false)
            }
        } catch {
            onToast(L("Ошибка запуска аудита: %@", "\(error.localizedDescription)"), true)
        }
        isRunningAudit = false
    }

    /// Call only after the user confirmed the "real IP leaves the Mac" warning. Re-runs the audit on success.
    public func acquireReferenceIP() async {
        guard !isAcquiringReference else { return }
        isAcquiringReference = true
        defer { isAcquiringReference = false }
        do {
            try await service.acquireReferenceIP()
            onToast(L("Эталонный IP получен (действует до смены сети, до 1 часа)"), false)
            await runSecurityAudit()
        } catch {
            onToast(L("Не удалось получить эталонный IP: %@", "\(error.localizedDescription)"), true)
        }
    }

    public func loadDiagnosticsLogs(silent: Bool = false) async {
        guard !isLoadingDiagnostics else { return }
        isLoadingDiagnostics = true
        defer { isLoadingDiagnostics = false }

        do {
            diagnosticsSnapshot = try await service.fetchDiagnosticLogs()
            diagnosticsLoadError = nil
        } catch {
            diagnosticsLoadError = error.localizedDescription
            if !silent {
                onToast(L("Ошибка чтения логов: %@", "\(error.localizedDescription)"), true)
            }
        }
    }

    public func buildSupportReport() -> String {
        let snapState = onNeedStateSnapshot()
        let appVer = GitHubReleaseUpdater.shared.currentVersion
        let osVer = ProcessInfo.processInfo.operatingSystemVersionString
        let arch = GitHubReleaseInfo.currentArchitecture
        let generated = diagnosticsSnapshot?.generatedAt ?? ISO8601DateFormatter().string(from: Date())

        return DiagnosticsSupportReport.build(.init(
            appVersion: appVer,
            macOSVersion: osVer,
            architecture: arch,
            transportKind: snapState.transportKind,
            generatedAt: generated,
            isProtectionActive: snapState.isProtectionActive,
            status: snapState.status,
            servers: snapState.servers,
            auditReport: auditReport,
            logsSnapshot: diagnosticsSnapshot
        ))
    }

    public func prepareSupportReport() async -> String {
        if diagnosticsSnapshot == nil {
            await loadDiagnosticsLogs(silent: true)
        }
        return buildSupportReport()
    }

    public func saveSupportReportToFile(_ markdown: String) {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.nameFieldStringValue = DiagnosticsSupportReport.defaultFilename()
        panel.allowedContentTypes = [UTType.plainText]
        panel.title = L("Сохранить отчёт для поддержки")

        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try markdown.write(to: url, atomically: true, encoding: .utf8)
            onToast(L("Отчёт сохранён: %@", url.lastPathComponent), false)
        } catch {
            onToast(L("Не удалось сохранить отчёт: %@", error.localizedDescription), true)
        }
    }
}

/// Date, score and per-group counts of the last leak audit (`UserDefaults`, no check details).
public struct AuditSummary: Equatable, Sendable {
    public let date: Date
    public let passed: Bool
    public let passedCount: Int
    public let total: Int
    /// `nil` for summaries saved before Overview v2.
    public let verdict: AuditPresentation.Verdict?
    public let groups: [AuditGroupDigest]?

    private static let key = "lastAuditSummary"

    public init(date: Date, passed: Bool, passedCount: Int, total: Int,
                verdict: AuditPresentation.Verdict? = nil, groups: [AuditGroupDigest]? = nil) {
        self.date = date
        self.passed = passed
        self.passedCount = passedCount
        self.total = total
        self.verdict = verdict
        self.groups = groups
    }

    public static func load(_ defaults: UserDefaults = .standard) -> AuditSummary? {
        guard let raw = defaults.dictionary(forKey: key),
              let at = raw["at"] as? Double, let passed = raw["passed"] as? Bool,
              let count = raw["passedCount"] as? Int, let total = raw["total"] as? Int, total > 0 else { return nil }
        let verdict = (raw["verdict"] as? String).flatMap(AuditPresentation.Verdict.init(rawValue:))
        let groups = (raw["groups"] as? [[String: Any]]).map { list in
            list.compactMap { item -> AuditGroupDigest? in
                guard let id = item["group"] as? Int, let group = AuditGroup(rawValue: id),
                      let status = (item["status"] as? String).flatMap(AuditGroupDigest.Status.init(rawValue:)),
                      let passed = item["passed"] as? Int, let applicable = item["applicable"] as? Int,
                      let waiting = item["waiting"] as? Int else { return nil }
                return AuditGroupDigest(group: group, passed: passed, applicable: applicable, waiting: waiting, status: status)
            }
        }
        return AuditSummary(date: Date(timeIntervalSince1970: at), passed: passed, passedCount: count, total: total,
                            verdict: verdict, groups: groups?.isEmpty == true ? nil : groups)
    }

    public func save(_ defaults: UserDefaults = .standard) {
        var raw: [String: Any] = ["at": date.timeIntervalSince1970, "passed": passed, "passedCount": passedCount, "total": total]
        if let verdict { raw["verdict"] = verdict.rawValue }
        if let groups {
            raw["groups"] = groups.map {
                ["group": $0.group.rawValue, "status": $0.status.rawValue,
                 "passed": $0.passed, "applicable": $0.applicable, "waiting": $0.waiting] as [String: Any]
            }
        }
        defaults.set(raw, forKey: Self.key)
    }
}
