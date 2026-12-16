import SwiftUI
import AppKit
import Darwin

public struct DiagnosticsView: View {
    @Bindable var vm: NukeroViewModel

    enum SubTab: String, CaseIterable, Identifiable {
        case audit = "Аудит утечек"
        case logs = "Системные логи"

        var id: String { rawValue }

        /// Display name in the chosen language (the raw value is the stable Russian key).
        var title: String { L(rawValue) }
    }

    enum LogSource: String, CaseIterable, Identifiable {
        case singbox = "sing-box"
        case xray = "Xray"
        case awg = "AmneziaWG"
        case pf = "PF / Boot"
        case netwatch = "NetWatch"
        case pfRules = "PF Rules"
        case dns = "DNS (scutil)"
        case utun = "utun99"

        var id: String { rawValue }
    }

    @State private var selectedTab: SubTab = .audit
    @State private var selectedSource: LogSource = .singbox
    @State private var autoRefreshEnabled: Bool = false
    @State private var wordWrapEnabled: Bool = true
    @State private var logSearchQuery: String = ""
    @State private var autoRefreshTask: Task<Void, Never>? = nil
    @State private var renderedAttributedLogs: AttributedString = AttributedString()
    @State private var renderTask: Task<Void, Never>? = nil
    @State private var showSupportExportSheet: Bool = false
    @State private var showReferenceConsent: Bool = false
    @State private var supportReportPreview: String = ""
    @State private var isPreparingSupportReport: Bool = false

    public init(vm: NukeroViewModel) {
        self.init(vm: vm, initialTab: .audit)
    }

    init(vm: NukeroViewModel, initialTab: SubTab) {
        self.vm = vm
        _selectedTab = State(initialValue: initialTab)
    }

    private var currentRawText: String {
        guard let snap = vm.diagnosticsSnapshot else {
            return L("Нажмите «Обновить», чтобы загрузить последние 150 строк логов и состояние PF/DNS/utun99.")
        }
        switch selectedSource {
        case .singbox: return snap.logs.singbox
        case .xray: return snap.logs.xray
        case .awg: return snap.logs.awg ?? L("(Лог AmneziaWG недоступен: обновите системные компоненты)")
        case .pf: return snap.logs.pf
        case .netwatch: return snap.logs.netwatch ?? L("(Лог NetWatch недоступен)")
        case .pfRules: return snap.system.pfRules
        case .dns: return snap.system.dns
        case .utun: return snap.system.utun
        }
    }

    private var filteredRawText: String {
        let cleaned = VGFormatters.stripANSI(currentRawText)
        let query = logSearchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return cleaned }
        let matched = cleaned
            .components(separatedBy: .newlines)
            .filter { $0.localizedCaseInsensitiveContains(query) }
        return matched.isEmpty ? L("(Совпадений по «%@» не найдено)", "\(query)") : matched.joined(separator: "\n")
    }

    private var auditTabLabel: String {
        if let report = vm.auditReport {
            return L("Аудит утечек (%@/%@)", "\(report.passedCount)", "\(report.total)")
        }
        return L("Аудит утечек")
    }

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Диагностика и логи"),
                subtitle: L("Проверки и отчёты")
            ) {
                ViewThatFits(in: .horizontal) {
                    diagnosticsHeaderActions(iconOnly: false)
                        .fixedSize(horizontal: true, vertical: false)
                    diagnosticsHeaderActions(iconOnly: true)
                }
            }

            SakugaTabs(
                items: [
                    SakugaTabItem(id: SubTab.audit, title: auditTabLabel),
                    SakugaTabItem(id: SubTab.logs, title: SubTab.logs.title)
                ],
                selection: $selectedTab
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, VGTokens.Spacing.pagePadding)
            .padding(.top, VGTokens.Spacing.cardPaddingCompact)

            if selectedTab == .audit {
                ScrollView {
                    auditSection
                        .padding(VGTokens.Spacing.pagePadding)
                }
            } else {
                logsSection
                    .padding(VGTokens.Spacing.pagePadding)
            }
        }
        .onAppear {
            if vm.diagnosticsSnapshot == nil {
                Task { await vm.loadDiagnosticsLogs(silent: true) }
            }
            scheduleLogRender(debounced: false)
            updateAutoRefreshLoop()
        }
        .onDisappear {
            renderTask?.cancel()
            renderTask = nil
            stopAutoRefreshLoop()
        }
        .onChange(of: autoRefreshEnabled) { _, _ in
            updateAutoRefreshLoop()
        }
        .onChange(of: selectedTab) { _, nextTab in
            updateAutoRefreshLoop()
            if nextTab == .logs {
                scheduleLogRender(debounced: false)
            }
        }
        .onChange(of: selectedSource) { _, _ in
            scheduleLogRender(debounced: false)
        }
        .onChange(of: vm.diagnosticsSnapshot?.generatedAt) { _, _ in
            scheduleLogRender(debounced: false)
        }
        .onChange(of: logSearchQuery) { _, _ in
            scheduleLogRender(debounced: true)
        }
        .sheet(isPresented: $showSupportExportSheet) {
            supportExportPreviewSheet
        }
    }

    @ViewBuilder
    private func diagnosticsHeaderActions(iconOnly: Bool) -> some View {
        HStack(spacing: iconOnly ? 8 : 10) {
            SakugaButton(L("Отчёт MD"), systemImage: "doc.on.doc", variant: .secondary, impact: .medium, iconOnly: iconOnly) {
                vm.copyDiagnosticsMarkdownReport()
            }
            .help(L("Скопировать сводный диагностический отчёт в Markdown"))

            SakugaButton(L("Экспорт для поддержки…"), systemImage: "square.and.arrow.up", variant: .primary, impact: .medium, iconOnly: iconOnly) {
                isPreparingSupportReport = true
                Task {
                    let text = await vm.prepareSupportReport()
                    supportReportPreview = text
                    isPreparingSupportReport = false
                    showSupportExportSheet = true
                }
            }
            .disabled(isPreparingSupportReport)
            .help(L("Предпросмотр и сохранение обезличенного отчёта для поддержки"))
        }
    }

    private var supportExportPreviewSheet: some View {
        VStack(spacing: 0) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Отчёт для поддержки"))
                        .font(VGTokens.Typography.sheetTitle)
                    Text(L("Ключи, токены, адреса серверов и локальные IP скрыты. Проверьте текст перед отправкой."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
                Spacer()
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            ScrollView {
                Text(supportReportPreview)
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)
                    .padding(12)
            }
            .frame(minHeight: 340, maxHeight: 460)
            .background(SakugaTheme.surface2)

            Divider().overlay(SakugaTheme.divider)

            HStack {
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light) {
                    showSupportExportSheet = false
                }
                Spacer()
                SakugaButton(L("Скопировать"), systemImage: "doc.on.doc", variant: .secondary, impact: .medium) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(supportReportPreview, forType: .string)
                    vm.showToast(L("Отчёт для поддержки скопирован"), isError: false)
                }
                SakugaButton(L("Сохранить файл…"), systemImage: "square.and.arrow.down", variant: .primary, impact: .medium) {
                    vm.saveSupportReportToFile(supportReportPreview)
                    showSupportExportSheet = false
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 660)
        .background(SakugaTheme.background)
    }

    // MARK: - 16-Point Audit Checklist
    private var auditSection: some View {
        VGCard(padding: 18) {
            VStack(alignment: .leading, spacing: 14) {
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .center, spacing: VGTokens.Spacing.gridGap) {
                        auditHeaderTitle
                        Spacer(minLength: VGTokens.Spacing.inlineGap)
                        auditHeaderActions
                    }

                    VStack(alignment: .leading, spacing: VGTokens.Spacing.inlineGap) {
                        auditHeaderTitle
                        auditHeaderActions
                    }
                }

                if vm.isRunningAudit {
                    SakugaProgress(label: L("Выполняется 16-точечный аудит утечек…"))
                }

                if currentSessionHoldsGid888() {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.octagon.fill")
                            .foregroundStyle(VGTokens.Colors.statusDanger)
                            .accessibilityHidden(true)
                        Text(L("Текущая пользовательская сессия всё ещё содержит GID 888 (nukero). Выйдите из системы или перезагрузите Mac для полной изоляции профиля браузера."))
                            .font(VGTokens.Typography.captionEmphasis)
                            .foregroundStyle(VGTokens.Colors.statusDanger)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                    }
                    .padding(10)
                    .background(VGTokens.Colors.statusDanger.opacity(0.10), in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                }

                if let report = vm.auditReport {
                    Divider().overlay(SakugaTheme.divider)

                    HStack(spacing: 8) {
                        let summaryColor: Color = report.passed
                            ? VGTokens.Colors.statusProtected
                            : (report.failedCount > 0 ? VGTokens.Colors.statusDanger : VGTokens.Colors.statusWarning)
                        Image(systemName: report.passed ? "checkmark.circle.fill" : (report.failedCount > 0 ? "xmark.octagon.fill" : "exclamationmark.triangle.fill"))
                            .foregroundStyle(summaryColor)
                            .accessibilityHidden(true)
                        Text(auditSummaryText(report))
                            .font(VGTokens.Typography.captionStrong)
                            .monospacedDigit()
                            .foregroundStyle(summaryColor)
                        Spacer()
                    }

                    LazyVStack(spacing: 6) {
                        ForEach(report.tests) { test in
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: auditIconName(for: test.status))
                                    .font(VGTokens.Typography.body)
                                    .foregroundStyle(auditColor(for: test.status))
                                    .padding(.top, 1)
                                    .accessibilityHidden(true)

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(test.name)
                                        .font(VGTokens.Typography.captionStrong)
                                        .foregroundStyle(VGTokens.Colors.textPrimary)
                                    Text(test.localizedDetails)
                                        .font(VGTokens.Typography.caption)
                                        .foregroundStyle(VGTokens.Colors.textSecondary)
                                }
                                Spacer(minLength: 8)

                                VGStatusBadge(
                                    test.status.rawValue.uppercased(),
                                    tone: auditBadgeTone(for: test.status)
                                )
                            }
                            .padding(10)
                            .background(VGTokens.Colors.surfaceLevel2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                        }
                    }
                } else if !vm.isRunningAudit {
                    HStack(spacing: 8) {
                        Image(systemName: "info.circle")
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .accessibilityHidden(true)
                        Text(L("Нажмите «Проверить утечки», чтобы выполнить 16 активных тестов изоляции."))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                        Spacer()
                    }
                    .padding(10)
                    .background(VGTokens.Colors.surfaceLevel2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                }
            }
        }
    }

    private var auditHeaderTitle: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(L("Комплексный аудит утечек (nukero test)"))
                .font(VGTokens.Typography.sectionTitle)
                .foregroundStyle(VGTokens.Colors.textPrimary)
            Text(L("Проверка ядра PF, изоляции GID 888/889/890, mDNS, utun99, netwatch и выходного IP"))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
        }
    }

    private var auditHeaderActions: some View {
        HStack(spacing: VGTokens.Spacing.inlineGap) {
            if let report = vm.auditReport {
                VGCopyButton(
                    formatAuditPlain(report),
                    label: L("Скопировать отчёт"),
                    helpText: L("Скопировать результаты аудита")
                )
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(VGTokens.Colors.surfaceLevel2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .strokeBorder(VGTokens.Colors.borderSubtle, lineWidth: 1.2)
                )
            }

            SakugaButton(
                vm.isRunningAudit ? L("Выполняется…") : L("Проверить утечки"),
                systemImage: "play.fill",
                variant: .primary,
                impact: .high,
                isLoading: vm.isRunningAudit
            ) {
                Task { await vm.runSecurityAudit() }
            }
            .disabled(vm.isRunningAudit)

            VStack(alignment: .leading, spacing: 6) {
                Text(L("Без эталонного IP проверки выхода дают UNKNOWN: сравнивать не с чем."))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                SakugaButton(
                    vm.isAcquiringReference ? L("Выполняется…") : L("Получить эталонный IP"),
                    systemImage: "network",
                    variant: .secondary,
                    impact: .medium,
                    isLoading: vm.isAcquiringReference
                ) {
                    showReferenceConsent = true
                }
                .disabled(vm.isAcquiringReference || vm.isRunningAudit)
            }
            .confirmationDialog(
                L("Получить эталонный IP?"),
                isPresented: $showReferenceConsent,
                titleVisibility: .visible
            ) {
                Button(L("Отправить мой реальный IP")) {
                    Task { await vm.acquireReferenceIP() }
                }
                Button(L("Отмена"), role: .cancel) {}
            } message: {
                Text(L("Ваш реальный IP-адрес будет отправлен внешнему сервису api.ipify.org в обход VPN. Он нужен только чтобы проверить, что выход туннеля с ним не совпадает. Адрес хранится в памяти на этом Mac до 1 часа и сбрасывается при смене сети."))
            }
        }
    }

    // MARK: - Full-Height Logs Viewer
    private var logsSection: some View {
        VGCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("Системные логи (последние 150 строк)"))
                            .font(VGTokens.Typography.sectionTitle)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                        if let snap = vm.diagnosticsSnapshot {
                            Text(L("Обновлено в %@", "\(VGFormatters.formatLocalTimeFromISO(snap.generatedAt))"))
                                .font(VGTokens.Typography.caption)
                                .monospacedDigit()
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                        }
                    }

                    Spacer()

                    HStack(spacing: 6) {
                        Text(L("Перенос строк"))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                        SakugaCompactToggle(isOn: $wordWrapEnabled, label: L("Перенос строк"))
                    }

                    HStack(spacing: 6) {
                        Text(L("Авто (5с)"))
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                        SakugaCompactToggle(isOn: $autoRefreshEnabled, label: L("Автообновление логов каждые 5 секунд"))
                    }

                    SakugaButton(
                        L("Обновить"),
                        systemImage: "arrow.clockwise",
                        variant: .secondary,
                        impact: .medium,
                        compact: true,
                        isLoading: vm.isLoadingDiagnostics
                    ) {
                        Task { await vm.loadDiagnosticsLogs(silent: false) }
                    }
                    .disabled(vm.isLoadingDiagnostics)
                }

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: VGTokens.Spacing.inlineGap) {
                        SakugaTabs(
                            items: LogSource.allCases.map { SakugaTabItem(id: $0, title: $0.rawValue) },
                            selection: $selectedSource,
                            compact: true
                        )
                        .fixedSize()

                        Spacer(minLength: VGTokens.Spacing.inlineGap)

                        VGSearchField(L("Фильтр строк…"), text: $logSearchQuery)
                            .frame(minWidth: 160, maxWidth: 220)
                    }

                    HStack(spacing: VGTokens.Spacing.inlineGap) {
                        Picker(L("Источник лога"), selection: $selectedSource) {
                            ForEach(LogSource.allCases) { source in
                                Text(source.rawValue).tag(source)
                            }
                        }
                        .labelsHidden()
                        .fixedSize()
                        VGSearchField(L("Фильтр строк…"), text: $logSearchQuery)
                    }
                }

                // Clean ANSI-stripped & highlighted log viewer (rendered asynchronously off body)
                Group {
                    if wordWrapEnabled {
                        ScrollView(.vertical) {
                            Text(renderedAttributedLogs)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                    } else {
                        ScrollView([.vertical, .horizontal]) {
                            Text(renderedAttributedLogs)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: true, vertical: false)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(12)
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(VGTokens.Colors.surfaceLevel2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .strokeBorder(VGTokens.Colors.borderSubtle, lineWidth: 0.75)
                )

                HStack {
                    Spacer()
                    VGCopyButton(
                        filteredRawText,
                        label: L("Копировать «%@»", "\(selectedSource.rawValue)"),
                        helpText: L("Скопировать содержимое текущей вкладки логов")
                    )
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(VGTokens.Colors.surfaceLevel2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                            .strokeBorder(VGTokens.Colors.borderSubtle, lineWidth: 0.75)
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func currentSessionHoldsGid888() -> Bool {
        let count = Darwin.getgroups(0, nil)
        guard count > 0 else { return false }
        var gids = [gid_t](repeating: 0, count: Int(count))
        let actual = Darwin.getgroups(count, &gids)
        guard actual > 0 else { return false }
        return gids.prefix(Int(actual)).contains(888)
    }

    private func auditSummaryText(_ report: AuditReport) -> String {
        if report.passed {
            return L("Все %@ проверок успешно пройдены: утечек нет", "\(report.total)")
        }
        return "PASS: \(report.passedCount) · DEGRADED: \(report.degradedCount) · UNKNOWN: \(report.unknownCount) · FAIL: \(report.failedCount)"
    }

    private func auditIconName(for status: AuditStatus) -> String {
        switch status {
        case .pass: return "checkmark.circle.fill"
        case .degraded: return "exclamationmark.triangle.fill"
        case .unknown: return "questionmark.circle.fill"
        case .fail: return "xmark.circle.fill"
        }
    }

    private func auditColor(for status: AuditStatus) -> Color {
        switch status {
        case .pass: return VGTokens.Colors.statusProtected
        case .degraded: return VGTokens.Colors.statusWarning
        case .unknown: return .secondary
        case .fail: return VGTokens.Colors.statusDanger
        }
    }

    private func auditBadgeTone(for status: AuditStatus) -> VGStatusBadge.Tone {
        switch status {
        case .pass: return .protected
        case .degraded: return .warning
        case .unknown: return .neutral
        case .fail: return .danger
        }
    }

    private func formatAuditPlain(_ report: AuditReport) -> String {
        var lines: [String] = [
            "Nukero Audit: \(report.passedCount)/\(report.total) PASS (DEGRADED: \(report.degradedCount), UNKNOWN: \(report.unknownCount), FAIL: \(report.failedCount))"
        ]
        for item in report.tests {
            lines.append("[\(item.status.rawValue.uppercased())] \(item.name): \(item.localizedDetails)")
        }
        return lines.joined(separator: "\n")
    }

    private func scheduleLogRender(debounced: Bool) {
        renderTask?.cancel()
        let rawText = filteredRawText
        let query = logSearchQuery
        renderTask = Task { @MainActor in
            if debounced {
                try? await Task.sleep(nanoseconds: 120_000_000)
                guard !Task.isCancelled else { return }
            }
            let rendered = await Task.detached(priority: .userInitiated) {
                VGFormatters.attributedLogs(from: rawText, searchQuery: query)
            }.value
            guard !Task.isCancelled else { return }
            self.renderedAttributedLogs = rendered
        }
    }

    private func updateAutoRefreshLoop() {
        stopAutoRefreshLoop()
        guard selectedTab == .logs && autoRefreshEnabled else { return }
        autoRefreshTask = Task { @MainActor in
            while !Task.isCancelled && autoRefreshEnabled && selectedTab == .logs {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled && autoRefreshEnabled && selectedTab == .logs else { break }
                await vm.loadDiagnosticsLogs(silent: true)
            }
        }
    }

    private func stopAutoRefreshLoop() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
    }
}
