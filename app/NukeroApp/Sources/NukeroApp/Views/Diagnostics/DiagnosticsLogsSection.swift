import SwiftUI
import AppKit
import NukeroSchema

/// Where a log tab reads from in `nukero logs --json`.
enum DiagnosticsLogSource: String, CaseIterable, Identifiable, Hashable {
    case singbox, xray, awg, netwatch, pf, pfRules, dns, utun

    var id: String { rawValue }

    /// Daemon logs are parsed into entries; the system sources are snapshots shown as plain text.
    var isSnapshot: Bool { self == .pfRules || self == .dns || self == .utun }

    var title: String {
        switch self {
        case .singbox: return L("Туннель")
        case .xray: return L("Движок · Xray")
        case .awg: return L("Движок · AmneziaWG")
        case .netwatch: return L("Сетевой сторож")
        case .pf: return L("Запуск защиты (PF)")
        case .pfRules: return L("Правила PF")
        case .dns: return L("Настройки DNS")
        case .utun: return L("Интерфейс utun99")
        }
    }

    var summary: String {
        switch self {
        case .singbox: return L("sing-box: соединения программ и DNS через туннель")
        case .xray: return L("Xray: связь с сервером")
        case .awg: return L("AmneziaWG: связь с сервером")
        case .netwatch: return L("Следит за сном Mac, сменой сети и переключением серверов")
        case .pf: return L("Включение и выключение блокировки PF")
        case .pfRules: return L("Снимок действующих правил блокировки, адреса серверов скрыты")
        case .dns: return L("Снимок настроек DNS macOS (scutil --dns)")
        case .utun: return L("Снимок интерфейса туннеля utun99")
        }
    }

    func text(in snapshot: DiagnosticsLogsSnapshot) -> String? {
        switch self {
        case .singbox: return snapshot.logs.singbox
        case .xray: return snapshot.logs.xray
        case .awg: return snapshot.logs.awg
        case .netwatch: return snapshot.logs.netwatch
        case .pf: return snapshot.logs.pf
        case .pfRules: return snapshot.system.pfRules
        case .dns: return snapshot.system.dns
        case .utun: return snapshot.system.utun
        }
    }
}

/// «Журналы»: the three logs people need (tunnel, active engine, network watcher), the rest under «Ещё».
/// Lines are parsed (time, level, message), identical runs fold into one row, newest first.
struct DiagnosticsLogsSection: View {
    @Bindable var vm: NukeroViewModel
    @Environment(\.isWindowVisuallyVisible) private var isWindowVisuallyVisible

    @State private var source: DiagnosticsLogSource = .singbox
    @State private var levelFilter: LogLevelFilter = .all
    @State private var query: String = ""
    @State private var wrapLines: Bool = true
    @State private var autoRefresh: Bool = false
    @State private var autoRefreshTask: Task<Void, Never>? = nil
    @State private var reparseTask: Task<Void, Never>? = nil
    @State private var parsed: [DiagnosticsLogSource: ParsedLog] = [:]
    @State private var cachedVisibleEntries: [LogEntry] = []
    @State private var expanded: Set<Int> = []

    private var engineSource: DiagnosticsLogSource {
        vm.status.upstreamEngine == .amneziaWG ? .awg : .xray
    }

    private var mainSources: [DiagnosticsLogSource] { [.singbox, engineSource, .netwatch] }

    private var extraSources: [DiagnosticsLogSource] {
        [engineSource == .awg ? .xray : .awg, .pf, .pfRules, .dns, .utun]
    }

    private var currentLog: ParsedLog { parsed[source] ?? .empty }

    private func recomputeVisibleEntries() {
        cachedVisibleEntries = LogParser.visible(currentLog, level: levelFilter, query: query)
    }

    var body: some View {
        VGCard(padding: 0) {
            VStack(spacing: 0) {
                toolbar
                    .padding(14)
                Divider().overlay(SakugaTheme.divider)
                if !source.isSnapshot, vm.diagnosticsSnapshot != nil, currentLog.unavailableReason == nil {
                    summaryBar
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                    Divider().overlay(SakugaTheme.divider)
                }
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(SakugaTheme.surface2.opacity(0.55))
                Divider().overlay(SakugaTheme.divider)
                footer
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            reparse()
            updateAutoRefreshLoop()
        }
        .onDisappear {
            stopAutoRefreshLoop()
            reparseTask?.cancel()
            reparseTask = nil
        }
        .onChange(of: vm.diagnosticsSnapshot?.generatedAt) { _, _ in reparse() }
        .onChange(of: vm.status.upstreamEngine) { _, _ in
            if source == .xray || source == .awg { source = engineSource }
        }
        .onChange(of: source) { _, _ in
            expanded.removeAll()
            levelFilter = .all
            recomputeVisibleEntries()
        }
        .onChange(of: levelFilter) { _, _ in recomputeVisibleEntries() }
        .onChange(of: query) { _, _ in recomputeVisibleEntries() }
        .onChange(of: autoRefresh) { _, _ in updateAutoRefreshLoop() }
        .onChange(of: isWindowVisuallyVisible) { _, visible in
            if visible {
                updateAutoRefreshLoop()
                if autoRefresh {
                    Task { await vm.loadDiagnosticsLogs(silent: true) }
                }
            } else {
                stopAutoRefreshLoop()
            }
        }
    }

    // MARK: Toolbar

    private var toolbar: some View {
        HStack(spacing: VGTokens.Spacing.inlineGap) {
            SakugaTabs(
                items: tabSources.map { SakugaTabItem(id: $0, title: $0.title) },
                selection: $source,
                compact: true
            )
            .fixedSize()

            SakugaMenuButton {
                ForEach(extraSources) { extra in
                    Button {
                        source = extra
                    } label: {
                        Label { Text(extra.title) } icon: { SakugaMenuCheck(extra == source) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Text(L("Ещё"))
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .black)).accessibilityHidden(true)
                }
                .font(VGTokens.Typography.captionEmphasis)
                .foregroundStyle(SakugaTheme.ink)
                .padding(.horizontal, 12)
                .frame(height: 28)
                .overlay(Capsule().strokeBorder(SakugaTheme.ink, lineWidth: SakugaTheme.Metrics.borderWidth))
            }
            .fixedSize()
            .help(L("Другие журналы и снимки состояния для поддержки"))

            Spacer(minLength: VGTokens.Spacing.inlineGap)

            VGSearchField(L("Фильтр строк…"), text: $query)
                .frame(minWidth: 150, maxWidth: 220)

            SakugaButton(
                L("Обновить"),
                systemImage: "arrow.clockwise",
                variant: .secondary,
                impact: .light,
                compact: true,
                isLoading: vm.isLoadingDiagnostics
            ) {
                Task { await vm.loadDiagnosticsLogs(silent: false) }
            }
            .disabled(vm.isLoadingDiagnostics)
        }
    }

    /// The three main tabs, plus the chosen «Ещё» source as a fourth tab while it is open.
    private var tabSources: [DiagnosticsLogSource] {
        mainSources.contains(source) ? mainSources : mainSources + [source]
    }

    // MARK: Summary

    private var summaryBar: some View {
        let log = currentLog
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(source.summary)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                Text(lastEntryText(log))
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .monospacedDigit()
            }
            Spacer(minLength: 8)
            levelChip(.all, title: L("Все"), color: VGTokens.Colors.textPrimary)
            levelChip(.errors, title: L("Ошибки: %@", "\(log.errorCount)"), color: VGTokens.Colors.statusDanger)
                .disabled(log.errorCount == 0)
            levelChip(.warnings, title: L("Предупреждения: %@", "\(log.warningCount)"), color: VGTokens.Colors.statusWarning)
                .disabled(log.warningCount == 0)
        }
    }

    private func lastEntryText(_ log: ParsedLog) -> String {
        let lines = L("строк: %@", "\(log.lineCount)")
        guard let last = log.lastDate else { return lines }
        return L("Последняя запись %@ · %@", Self.relative(last), lines)
    }

    private func levelChip(_ filter: LogLevelFilter, title: String, color: Color) -> some View {
        let isOn = levelFilter == filter
        return Button {
            levelFilter = isOn && filter != .all ? .all : filter
        } label: {
            Text(title)
                .font(VGTokens.Typography.captionStrong)
                .monospacedDigit()
                .foregroundStyle(color)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(isOn ? color.opacity(0.16) : Color.clear))
                .overlay(Capsule().strokeBorder(isOn ? color.opacity(0.8) : SakugaTheme.divider, lineWidth: 1.2))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        if let snapshot = vm.diagnosticsSnapshot {
            if source.isSnapshot {
                snapshotText(source.text(in: snapshot) ?? "")
            } else if let reason = currentLog.unavailableReason {
                emptyState(icon: "doc.text.magnifyingglass", title: unavailableTitle(reason), detail: unavailableDetail(reason))
            } else {
                let entries = cachedVisibleEntries
                if entries.isEmpty {
                    emptyState(
                        icon: "line.3.horizontal.decrease.circle",
                        title: L("Нет строк по этому фильтру"),
                        detail: L("Сбросьте фильтр или выберите «Все».")
                    )
                } else {
                    entriesList(entries)
                }
            }
        } else if let error = vm.diagnosticsLoadError {
            VStack {
                VGErrorBanner(message: L("Не удалось прочитать журналы: %@", error), retryTitle: L("Повторить")) {
                    Task { await vm.loadDiagnosticsLogs(silent: false) }
                }
                Spacer()
            }
            .padding(14)
        } else {
            VStack {
                Spacer()
                SakugaProgress(label: L("Читаем журналы…"))
                Spacer()
            }
            .padding(24)
        }
    }

    /// The backend placeholder is Russian-only; the title is localized, the path or errno stays as detail.
    private static let outdatedBackend = "(backend-outdated)"

    private func unavailableTitle(_ reason: String) -> String {
        if reason == Self.outdatedBackend { return L("Журнал недоступен: обновите системные компоненты") }
        if reason.contains("errno") { return L("Журнал не удалось прочитать") }
        if reason.contains("/") { return L("Журнала ещё нет — этот компонент не запускался") }
        return L("Журнал пока пуст")
    }

    private func unavailableDetail(_ reason: String) -> String {
        reason.contains("/") ? reason : source.summary
    }

    private func entriesList(_ entries: [LogEntry]) -> some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(entries) { entry in
                    entryRow(entry)
                    Divider().overlay(SakugaTheme.divider.opacity(0.45))
                }
            }
        }
        // Newest entries are on top: open there, and start over when the source or filters change.
        // A refresh keeps the position so reading older lines is not interrupted every 5 s.
        .defaultScrollAnchor(.top)
        .id("\(source.rawValue)|\(levelFilter.rawValue)|\(query)")
    }

    private func entryRow(_ entry: LogEntry) -> some View {
        let isOpen = expanded.contains(entry.id)
        let color = Self.color(for: entry.level)
        return VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(entry.date.map(Self.shortTime) ?? "—")
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .frame(width: 92, alignment: .leading)
                    .help(entry.date.map(Self.fullTime) ?? "")

                Text(entry.message)
                    .font(entry.level == .error ? VGTokens.Typography.monoCaptionEmphasis : VGTokens.Typography.monoCaption)
                    .foregroundStyle(color)
                    .lineLimit(wrapLines || isOpen ? nil : 1)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: wrapLines || isOpen)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .textSelection(.enabled)

                if entry.repeatCount > 1 {
                    Text("×\(entry.repeatCount)")
                        .font(VGTokens.Typography.captionStrong)
                        .monospacedDigit()
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(SakugaTheme.surface2))
                        .help(repeatHelp(entry))
                }
            }

            if let hint = entry.hint {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "lightbulb")
                        .font(VGTokens.Typography.caption)
                        .accessibilityHidden(true)
                    Text(Self.explanation(hint))
                        .font(VGTokens.Typography.caption)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .foregroundStyle(VGTokens.Colors.textSecondary)
                .padding(.leading, 102)
            }

            if isOpen && entry.repeatCount > 1 {
                Text(entry.rawLines.suffix(40).joined(separator: "\n"))
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                    .background(SakugaTheme.background.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.leading, 102)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .overlay(alignment: .leading) {
            Rectangle()
                .fill(entry.level >= .warning ? color : Color.clear)
                .frame(width: 3)
        }
        .contentShape(Rectangle())
        .onTapGesture {
            guard entry.repeatCount > 1 || !wrapLines else { return }
            if isOpen { expanded.remove(entry.id) } else { expanded.insert(entry.id) }
        }
    }

    private func repeatHelp(_ entry: LogEntry) -> String {
        if let first = entry.firstDate, let last = entry.date, first != last {
            return L("Повторов: %@, с %@ по %@. Нажмите, чтобы увидеть все строки", "\(entry.repeatCount)", Self.shortTime(first), Self.shortTime(last))
        }
        return L("Повторов подряд: %@. Нажмите, чтобы увидеть все строки", "\(entry.repeatCount)")
    }

    private func snapshotText(_ text: String) -> some View {
        ScrollView(wrapLines ? .vertical : [.vertical, .horizontal]) {
            Text(LogParser.stripANSI(text))
                .font(VGTokens.Typography.monoCaption)
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .textSelection(.enabled)
                .fixedSize(horizontal: !wrapLines, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(14)
        }
    }

    private func emptyState(icon: String, title: String, detail: String) -> some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: icon)
                .font(.system(size: 28, weight: .semibold))
                .foregroundStyle(VGTokens.Colors.textSecondary)
                .accessibilityHidden(true)
            Text(title)
                .font(VGTokens.Typography.bodyEmphasis)
                .foregroundStyle(VGTokens.Colors.textPrimary)
            Text(detail)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
                .multilineTextAlignment(.center)
            Spacer()
        }
        .frame(maxWidth: .infinity)
        .padding(24)
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 14) {
            HStack(spacing: 6) {
                SakugaCompactToggle(isOn: $wrapLines, label: L("Перенос строк"))
                Text(L("Перенос строк"))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            HStack(spacing: 6) {
                SakugaCompactToggle(isOn: $autoRefresh, label: L("Обновлять каждые 5 секунд"))
                Text(L("Обновлять каждые 5 с"))
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            Spacer(minLength: 8)
            if let snap = vm.diagnosticsSnapshot {
                Text(L("Обновлено в %@", VGFormatters.formatLocalTimeFromISO(snap.generatedAt)))
                    .font(VGTokens.Typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            SakugaButton(L("Скопировать"), systemImage: "doc.on.doc", variant: .secondary, impact: .light, compact: true) {
                copyVisible()
            }
            .disabled(vm.diagnosticsSnapshot == nil)
            .help(L("Скопировать показанные строки в порядке времени"))
        }
    }

    private func copyVisible() {
        guard let snapshot = vm.diagnosticsSnapshot else { return }
        let text: String
        if source.isSnapshot || currentLog.unavailableReason != nil {
            text = LogParser.stripANSI(source.text(in: snapshot) ?? "")
        } else {
            text = LogParser.plainText(cachedVisibleEntries)
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        vm.showToast(L("Скопировано: «%@»", source.title), isError: false)
    }

    // MARK: Data

    private func reparse() {
        reparseTask?.cancel()
        guard let snapshot = vm.diagnosticsSnapshot else {
            parsed = [:]
            return
        }
        let inputs: [(DiagnosticsLogSource, String?)] = DiagnosticsLogSource.allCases
            .filter { !$0.isSnapshot }
            .map { ($0, $0.text(in: snapshot)) }
        let outdated = Self.outdatedBackend
        reparseTask = Task {
            let next = await Task.detached(priority: .userInitiated) {
                var result: [DiagnosticsLogSource: ParsedLog] = [:]
                for (src, text) in inputs {
                    if let text {
                        result[src] = LogParser.parse(text)
                    } else {
                        result[src] = ParsedLog(entries: [], unavailableReason: outdated)
                    }
                }
                return result
            }.value
            guard !Task.isCancelled else { return }
            parsed = next
            recomputeVisibleEntries()
        }
    }

    private func updateAutoRefreshLoop() {
        stopAutoRefreshLoop()
        guard autoRefresh && isWindowVisuallyVisible else { return }
        autoRefreshTask = Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled, autoRefresh else { break }
                await vm.loadDiagnosticsLogs(silent: true)
            }
        }
    }

    private func stopAutoRefreshLoop() {
        autoRefreshTask?.cancel()
        autoRefreshTask = nil
    }

    // MARK: Formatting

    static func color(for level: LogLevel) -> Color {
        switch level {
        case .error: return VGTokens.Colors.statusDanger
        case .warning: return VGTokens.Colors.statusWarning
        case .info: return VGTokens.Colors.textPrimary
        case .debug: return VGTokens.Colors.textSecondary
        }
    }

    static func explanation(_ hint: LogHint) -> String {
        switch hint {
        case .engineUnavailable:
            return L("Движок VPN не принимал соединения — обычно на несколько секунд при перезапуске или смене сервера. Если повторяется постоянно, проверьте сервер.")
        case .connectionClosed:
            return L("Сайт или программа закрыли соединение. Это нормально, не ошибка.")
        case .dnsFailed:
            return L("Не удалось узнать адрес сайта. Разовые сбои не страшны; если сайты не открываются — проверьте сервер.")
        case .timeout:
            return L("Удалённая сторона не ответила вовремя — часто из-за слабой сети.")
        case .awgRebind:
            return L("Сервер не ответил на рукопожатие, движок сменил порт и пробует снова. Бывает при плохой сети.")
        case .pfNoise:
            return L("Служебное сообщение macOS, не ошибка.")
        case .wake:
            return L("Mac проснулся — защита перепроверена.")
        case .networkChange:
            return L("Сменилась сеть — правила защиты обновлены.")
        case .engineFailedStart:
            return L("Движок не смог запуститься. Если это свежая запись — переподключитесь или отправьте отчёт в поддержку.")
        case .engineStarted:
            return L("Движок запущен.")
        case .serverRejected:
            return L("Сервер VPN не смог подключиться к этому сайту: сайт недоступен или закрыт со стороны сервера.")
        }
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = L10n.locale
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    private static let dayTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = L10n.locale
        f.setLocalizedDateFormatFromTemplate("dMMM HH:mm")
        return f
    }()

    private static let fullFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = L10n.locale
        f.dateStyle = .medium
        f.timeStyle = .medium
        return f
    }()

    static func shortTime(_ date: Date) -> String {
        Calendar.current.isDateInToday(date) ? timeFormatter.string(from: date) : dayTimeFormatter.string(from: date)
    }

    static func fullTime(_ date: Date) -> String { fullFormatter.string(from: date) }

    @MainActor
    private static var cachedRelativeFormatter: (localeId: String, formatter: RelativeDateTimeFormatter)?

    @MainActor
    static func relative(_ date: Date, now: Date = Date()) -> String {
        if now.timeIntervalSince(date) < 60 { return L("только что") }
        let locale = L10n.locale
        let f: RelativeDateTimeFormatter
        if let cached = cachedRelativeFormatter, cached.localeId == locale.identifier {
            f = cached.formatter
        } else {
            let created = RelativeDateTimeFormatter()
            created.locale = locale
            created.unitsStyle = .full
            cachedRelativeFormatter = (locale.identifier, created)
            f = created
        }
        return f.localizedString(for: date, relativeTo: now)
    }
}
