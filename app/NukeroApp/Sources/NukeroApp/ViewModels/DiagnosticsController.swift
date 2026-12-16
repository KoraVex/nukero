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
            let summary = AuditSummary(date: Date(), passed: report.passed, passedCount: report.passedCount, total: report.total)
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
        } catch {
            if !silent {
                onToast(L("Ошибка чтения логов: %@", "\(error.localizedDescription)"), true)
            }
        }
    }

    public func buildMarkdownReport() -> String {
        let snapState = onNeedStateSnapshot()
        let status = snapState.status
        var lines: [String] = []
        lines.append("# Nukero Diagnostic Report")
        lines.append("")
        lines.append("- **Generated:** \(diagnosticsSnapshot?.generatedAt ?? ISO8601DateFormatter().string(from: Date()))")
        lines.append("- **Protection Active:** \(snapState.isProtectionActive)")
        lines.append("- **PF Enabled:** \(status.pfEnabled) (Rules: \(status.pfRulesCount), Blocked packets: \(status.pfBlockedPackets))")
        let upstream = status.upstreamProcess
        lines.append("- **Upstream engine:** \(status.upstream?.summary ?? status.upstreamEngine.title), running=\(upstream.running), pid=\(upstream.pid.map(String.init) ?? "none")")
        lines.append("- **Xray:** running=\(status.xrayRunning.running), pid=\(status.xrayRunning.pid.map(String.init) ?? "none")")
        lines.append("- **sing-box:** running=\(status.singboxRunning.running), pid=\(status.singboxRunning.pid.map(String.init) ?? "none"), utun=\(status.utunInterface ?? "none")")
        lines.append("- **Active Server:** \(snapState.activeServerName ?? status.activeServerName ?? "none")")
        lines.append("")

        if let report = auditReport {
            lines.append("## \(report.total)-Point Leak Audit (\(report.passedCount)/\(report.total))")
            for item in report.tests {
                lines.append("- [\(item.passed ? "x" : " ")] **\(item.name)** — \(item.details)")
            }
            lines.append("")
        }

        if let snap = diagnosticsSnapshot {
            lines.append("## PF Rules")
            lines.append("```")
            lines.append(snap.system.pfRules)
            lines.append("```")
            lines.append("")
            lines.append("## utun99")
            lines.append("```")
            lines.append(snap.system.utun)
            lines.append("```")
            lines.append("")
            lines.append("## DNS (scutil --dns)")
            lines.append("```")
            lines.append(snap.system.dns)
            lines.append("```")
            lines.append("")
            lines.append("## sing-box Log (tail 150)")
            lines.append("```")
            lines.append(snap.logs.singbox)
            lines.append("```")
            lines.append("")
            lines.append("## Xray Log (tail 150)")
            lines.append("```")
            lines.append(snap.logs.xray)
            lines.append("```")
            lines.append("")
            if let awgLog = snap.logs.awg, !awgLog.isEmpty {
                lines.append("## AmneziaWG Log (tail 150)")
                lines.append("```")
                lines.append(awgLog)
                lines.append("```")
                lines.append("")
            }
            lines.append("## PF / Boot Log (tail 150)")
            lines.append("```")
            lines.append(snap.logs.pf)
            lines.append("```")
            if let netwatchLog = snap.logs.netwatch, !netwatchLog.isEmpty {
                lines.append("")
                lines.append("## NetWatch Log (tail 150)")
                lines.append("```")
                lines.append(netwatchLog)
                lines.append("```")
            }
        }

        return lines.joined(separator: "\n")
    }

    public func copyDiagnosticsMarkdownReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(buildMarkdownReport(), forType: .string)
        onToast(L("Markdown-отчёт скопирован в буфер"), false)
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

/// Date and score of the last leak audit (`UserDefaults`, no test details).
public struct AuditSummary: Equatable, Sendable {
    public let date: Date
    public let passed: Bool
    public let passedCount: Int
    public let total: Int

    private static let key = "lastAuditSummary"

    public static func load(_ defaults: UserDefaults = .standard) -> AuditSummary? {
        guard let raw = defaults.dictionary(forKey: key),
              let at = raw["at"] as? Double, let passed = raw["passed"] as? Bool,
              let count = raw["passedCount"] as? Int, let total = raw["total"] as? Int, total > 0 else { return nil }
        return AuditSummary(date: Date(timeIntervalSince1970: at), passed: passed, passedCount: count, total: total)
    }

    public func save(_ defaults: UserDefaults = .standard) {
        defaults.set(["at": date.timeIntervalSince1970, "passed": passed, "passedCount": passedCount, "total": total], forKey: Self.key)
    }
}
