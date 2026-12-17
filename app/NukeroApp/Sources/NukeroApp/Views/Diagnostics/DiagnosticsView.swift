import SwiftUI
import AppKit

/// «Диагностика»: the leak audit in plain words and the daemon logs, plus one anonymized support report.
public struct DiagnosticsView: View {
    @Bindable var vm: NukeroViewModel

    enum SubTab: String, CaseIterable, Identifiable {
        case audit = "Проверка защиты"
        case logs = "Журналы"

        var id: String { rawValue }

        /// Display name in the chosen language (the raw value is the stable Russian key).
        var title: String {
            switch self {
            case .audit: return L("Проверка защиты")
            case .logs: return L("Журналы")
            }
        }
    }

    @State private var selectedTab: SubTab = .audit
    @State private var showSupportExportSheet: Bool = false
    @State private var supportReportPreview: String = ""
    @State private var isPreparingSupportReport: Bool = false

    public init(vm: NukeroViewModel) {
        self.init(vm: vm, initialTab: .audit)
    }

    init(vm: NukeroViewModel, initialTab: SubTab) {
        self.vm = vm
        _selectedTab = State(initialValue: initialTab)
    }

    public var body: some View {
        VStack(spacing: 0) {
            VGPageHeader(
                title: L("Диагностика"),
                subtitle: L("Проверка защиты и журналы для поддержки")
            ) {
                SakugaButton(
                    L("Отчёт для поддержки…"),
                    systemImage: "square.and.arrow.up",
                    variant: .secondary,
                    impact: .medium,
                    isLoading: isPreparingSupportReport,
                    opensSheet: true
                ) {
                    openSupportReport()
                }
                .disabled(isPreparingSupportReport)
                .help(L("Предпросмотр обезличенного отчёта: проверка, состояние и журналы"))
            }

            SakugaTabs(
                items: SubTab.allCases.map { SakugaTabItem(id: $0, title: $0.title) },
                selection: $selectedTab
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, VGTokens.Spacing.pagePadding)
            .padding(.top, VGTokens.Spacing.cardPaddingCompact)

            switch selectedTab {
            case .audit:
                ScrollView {
                    DiagnosticsAuditSection(vm: vm)
                        .padding(VGTokens.Spacing.pagePadding)
                }
            case .logs:
                DiagnosticsLogsSection(vm: vm)
                    .padding(VGTokens.Spacing.pagePadding)
            }
        }
        .onAppear {
            if vm.diagnosticsSnapshot == nil {
                Task { await vm.loadDiagnosticsLogs(silent: true) }
            }
        }
        .sakugaSheet(isPresented: $showSupportExportSheet) {
            supportExportPreviewSheet
        }
    }

    private func openSupportReport() {
        isPreparingSupportReport = true
        Task {
            let text = await vm.prepareSupportReport()
            supportReportPreview = text
            isPreparingSupportReport = false
            showSupportExportSheet = true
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
                Text(L("Формат Markdown — удобно вставить в письмо или чат"))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                Spacer()
                SakugaButton(L("Закрыть"), variant: .secondary, impact: .light) {
                    showSupportExportSheet = false
                }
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
        .frame(width: 700)
        .background(SakugaTheme.background)
    }
}
