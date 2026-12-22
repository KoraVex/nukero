import SwiftUI
import AppKit

private struct WindowVisuallyVisibleKey: EnvironmentKey {
    static let defaultValue: Bool = true
}

extension EnvironmentValues {
    var isWindowVisuallyVisible: Bool {
        get { self[WindowVisuallyVisibleKey.self] }
        set { self[WindowVisuallyVisibleKey.self] = newValue }
    }
}

public struct MainContainerView: View {
    @Bindable var vm: NukeroViewModel
    private let releaseUpdater = GitHubReleaseUpdater.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.sakugaFX) private var fx
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @State private var diagnosticsTab: DiagnosticsView.SubTab = .audit
    @State private var selectedSection: NavigationSection = .dashboard
    @State private var isSidebarVisible: Bool = true
    @State private var showingUpdateSheet: Bool = false
    @State private var showingOnboarding: Bool = false
    @State private var didEvaluateOnboarding: Bool = false
    @State private var pendingDeepLink: DeepLinkPayload? = nil
    /// A `nukero://rules?…` link waiting for review in `RuleProfileImportSheet`.
    @State private var pendingRulesLink: RulesLinkItem? = nil
    @State private var showingCommandPalette: Bool = false
    @AppStorage(SubscriptionAlertNotifier.enabledKey) private var warnAboutSubscriptionExpiry: Bool = true
    @State private var deepLinkSendHwid: Bool = false
    @State private var isWindowAppeared: Bool = false
    @State private var isWindowVisuallyVisible: Bool = true

    private var isWindowEffectivelyVisible: Bool {
        isWindowAppeared && isWindowVisuallyVisible
    }

    public init(vm: NukeroViewModel) {
        self.vm = vm
    }

    private var isCalm: Bool { quietMode || reduceMotion }

    public var body: some View {
        SakugaStageContainer(isPopover: false) {
            HStack(spacing: 0) {
                if isSidebarVisible {
                    sidebarColumn
                        .frame(width: 224)
                        .background(SakugaTheme.background)
                        .transition(reduceMotion ? .opacity : .move(edge: .leading).combined(with: .opacity))

                    Rectangle()
                        .fill(SakugaTheme.divider)
                        .frame(width: 1.5)
                        .accessibilityHidden(true)
                }

                detailColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(VGTokens.Colors.backgroundContent)
            }
            .background(SakugaWindowChromeAccessor())
            .background(SakugaWindowVisibilityProbe(isWindowVisible: $isWindowVisuallyVisible))
            .environment(\.isWindowVisuallyVisible, isWindowEffectivelyVisible)
            .frame(minWidth: 820, minHeight: 560)
            .onChange(of: vm.requestedNavigationSection) { _, next in
                if let next {
                    withAnimation(VGTokens.Motion.snappy(reduceMotion: reduceMotion)) {
                        selectedSection = next
                    }
                    vm.requestedNavigationSection = nil
                }
            }
            .onChange(of: vm.requestedOpenUpdateSheet) { _, open in
                if open {
                    showingUpdateSheet = true
                    vm.requestedOpenUpdateSheet = false
                }
            }
            .onChange(of: vm.isProtectionActive) { _, _ in syncSessionLedgerMonitoring() }
            .onChange(of: isWindowVisuallyVisible) { _, _ in
                vm.setControlCenterVisible(isWindowEffectivelyVisible)
                syncSessionLedgerMonitoring()
            }
            .onAppear {
                isWindowAppeared = true
                vm.setControlCenterVisible(isWindowEffectivelyVisible)
                syncSessionLedgerMonitoring()
                consumePendingDeepLink()
                GitHubReleaseUpdater.shared.checkBundledBackendSync()
                // With a local repository the backend prompt depends on the repository's hash.
                if vm.hasLocalUpdateScript && vm.updateCheckResult == nil {
                    Task { await vm.checkForUpdates() }
                }
                if !didEvaluateOnboarding {
                    didEvaluateOnboarding = true
                    Task {
                        if releaseUpdater.backendInstalled && vm.servers.isEmpty {
                            await vm.loadServers()
                        }
                        let completed = UserDefaults.standard.bool(forKey: OnboardingPolicy.completedKey)
                        let installed = releaseUpdater.backendInstalled
                        let empty = vm.servers.isEmpty
                        if OnboardingPolicy.shouldShow(completed: completed, backendInstalled: installed, serversEmpty: empty) {
                            showingOnboarding = true
                        } else if !completed && installed && !empty {
                            UserDefaults.standard.set(true, forKey: OnboardingPolicy.completedKey)
                        }
                    }
                }
            }
            .onDisappear {
                isWindowAppeared = false
                vm.setControlCenterVisible(false)
                TrafficMonitorService.shared.stopMonitoring()
            }
            .onReceive(NotificationCenter.default.publisher(for: .nukeroDeepLinkReceived)) { _ in
                consumePendingDeepLink()
            }
            .sakugaSheet(item: $pendingDeepLink) { payload in
                deepLinkConfirmationSheet(payload)
            }
            .sakugaSheet(item: $pendingRulesLink) { item in
                RuleProfileImportSheet(vm: vm, initialInput: item.link)
            }
            .onReceive(NotificationCenter.default.publisher(for: AppRelauncher.dismissUpdateSheet)) { _ in
                showingUpdateSheet = false
            }
            .sakugaSheet(isPresented: $showingUpdateSheet) {
                AppUpdateSheetView(vm: vm)
            }
            .sakugaSheet(isPresented: $showingOnboarding) {
                OnboardingView(vm: vm)
            }
            .sakugaSheet(isPresented: $showingCommandPalette) {
                CommandPaletteSheet(vm: vm) { section in
                    selectSection(section)
                } openDiagnostics: { tab in
                    diagnosticsTab = tab
                    selectedSection = .diagnostics
                }
            }
            .sakugaSheet(isPresented: $vm.showingFeedbackSheet) {
                FeedbackSheet(vm: vm) { vm.showingFeedbackSheet = false }
            }
        }
    }

    private var sidebarColumn: some View {
        VStack(spacing: 0) {
            // Brand Header (clears macOS traffic lights cleanly)
            HStack(spacing: VGTokens.Spacing.inlineGap) {
                ZStack {
                    RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                        .fill(SakugaTheme.card)
                        .frame(width: 28, height: 28)
                        .overlay(
                            RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                                .strokeBorder(SakugaTheme.ink, lineWidth: 1.6)
                        )
                        .background(
                            RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                                .fill(SakugaTheme.softShadow)
                                .offset(x: 1.5, y: 2)
                        )

                    Image(systemName: "shield.lefthalf.filled")
                        .font(VGTokens.Typography.iconMedium)
                        .foregroundStyle(vm.isProtectionActive ? VGTokens.Colors.statusProtected : SakugaTheme.ink)
                }
                .accessibilityHidden(true)

                Text("Nukero")
                    .font(VGTokens.Typography.cardTitle)
                    .foregroundStyle(VGTokens.Colors.textPrimary)

                Spacer(minLength: 4)

                Button {
                    withAnimation(VGTokens.Motion.snappy(reduceMotion: reduceMotion)) {
                        isSidebarVisible = false
                    }
                } label: {
                    Image(systemName: "sidebar.left")
                        .font(VGTokens.Typography.iconMedium)
                }
                .buttonStyle(VGIconButtonStyle())
                .keyboardShortcut("s", modifiers: [.command, .option])
                .help(L("Скрыть боковую панель (⌥⌘S)"))
                .accessibilityLabel(L("Скрыть боковую панель"))
            }
            .padding(.horizontal, VGPrimitives.Space.s14)
            .padding(.top, 38)
            .padding(.bottom, VGPrimitives.Space.s12)

            Rectangle()
                .fill(SakugaTheme.divider)
                .frame(height: 1.5)
                .padding(.horizontal, VGPrimitives.Space.s14)
                .accessibilityHidden(true)

            Button {
                showingCommandPalette = true
            } label: {
                HStack(spacing: VGPrimitives.Space.s8) {
                    Image(systemName: "magnifyingglass")
                        .font(VGTokens.Typography.caption)
                        .accessibilityHidden(true)
                    Text(L("Быстрые действия"))
                        .font(VGTokens.Typography.caption)
                    Spacer(minLength: 0)
                    Text("⌘K")
                        .font(VGTokens.Typography.monoCaption)
                        .foregroundStyle(SakugaTheme.ink)
                        .padding(.horizontal, VGPrimitives.Space.s6)
                        .padding(.vertical, 1)
                        .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(SakugaTheme.surface2))
                }
                .foregroundStyle(SakugaTheme.dim)
                .padding(.horizontal, VGPrimitives.Space.s10)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous).fill(SakugaTheme.card))
                .overlay(RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous).strokeBorder(SakugaTheme.divider, lineWidth: 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .keyboardShortcut("k", modifiers: .command)
            .help(L("Быстрые действия (⌘K)"))
            .padding(.horizontal, VGPrimitives.Space.s12)
            .padding(.top, VGPrimitives.Space.s12)

            // Sakuga Sidebar Navigation
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: VGPrimitives.Space.s6) {
                    ForEach(NavigationSection.primary) { section in
                        sidebarItem(section)
                    }
                }
                .padding(.horizontal, VGPrimitives.Space.s12)
                .padding(.vertical, VGPrimitives.Space.s10)
            }

            Spacer(minLength: 0)

            // Sidebar footer: protection status + session clock, settings and feedback.
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s10) {
                if let notice = vm.updateNotice {
                    updateButton(notice, compact: false)
                }

                sidebarStatusLine
                .padding(VGPrimitives.Space.s10)
                .background(RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous).fill(SakugaTheme.card))
                .overlay(RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous).strokeBorder(SakugaTheme.divider, lineWidth: 1))

                HStack(spacing: VGPrimitives.Space.s8) {
                    sidebarItem(.settings)

                    Button {
                        vm.showingFeedbackSheet = true
                    } label: {
                        Image(systemName: "star.bubble")
                            .font(VGTokens.Typography.captionEmphasis)
                            .foregroundStyle(SakugaTheme.accentText)
                            .frame(width: 22)
                            .padding(.vertical, VGPrimitives.Space.s6)
                    }
                    .buttonStyle(VGSurfaceButtonStyle())
                    .help(L("Оценить и написать отзыв"))
                    .accessibilityLabel(L("Оценить и написать отзыв"))
                }
            }
            .padding(VGPrimitives.Space.s12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }


    private func updateButton(_ notice: UpdateNotice, compact: Bool) -> some View {
        Button {
            showingUpdateSheet = true
        } label: {
            HStack(spacing: VGPrimitives.Space.s8) {
                Image(systemName: notice.icon)
                    .font(VGTokens.Typography.iconMedium)
                    .foregroundStyle(SakugaTheme.accentText)
                VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                    Text(notice.title)
                        .font(VGTokens.Typography.cardTitle)
                        .foregroundStyle(SakugaTheme.ink)
                    if !compact {
                        Text(notice.detail)
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(SakugaTheme.dim)
                            .monospacedDigit()
                    }
                }
                .lineLimit(1)
                if !compact { Spacer(minLength: 0) }
                Image(systemName: "chevron.right")
                    .font(VGTokens.Typography.iconSmall)
                    .foregroundStyle(SakugaTheme.dim)
            }
            .padding(.horizontal, VGPrimitives.Space.s10)
            .padding(.vertical, compact ? VGPrimitives.Space.s4 : VGPrimitives.Space.s8)
        }
        .buttonStyle(VGSurfaceButtonStyle())
        .accessibilityLabel(Text(notice.title + ", " + notice.detail))
        .help(L("Обновление и обслуживание"))
        .transition(.opacity)
    }

    private var serversBadge: String? {
        guard warnAboutSubscriptionExpiry, let alert = vm.activeSubscriptionAlert, let days = alert.state.daysLeft else { return nil }
        return L("%@ дн.", "\(days)")
    }

    private func sidebarItem(_ section: NavigationSection) -> some View {
        SakugaSidebarItem(
            section: section,
            isSelected: selectedSection == section,
            isCalm: isCalm,
            badge: section == .server ? serversBadge : nil
        ) { rect in
            guard selectedSection != section else { return }
            let all = NavigationSection.allCases
            let dir: CGFloat = (all.firstIndex(of: section) ?? 0) >= (all.firstIndex(of: selectedSection) ?? 0) ? 1 : -1
            selectSection(section)
            if !isCalm {
                fx?.triggerTabLand(rect: rect, direction: dir)
            }
        }
    }

    private func selectSection(_ section: NavigationSection) {
        withAnimation(isCalm ? .easeInOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.65)) {
            diagnosticsTab = .audit
            selectedSection = section
        }
    }

    private var sidebarStatusTint: Color {
        vm.isProtectionActive ? VGTokens.Colors.statusProtected
            : ((vm.presentation.unconfirmed || vm.isPauseActive || vm.isTunnelRecovering) ? VGTokens.Colors.statusWarning : VGTokens.Colors.statusDanger)
    }

    @ViewBuilder
    private var sidebarStatusLine: some View {
        let needsClock = (vm.pauseEndDate != nil && vm.presentation == .paused) || vm.protectionSessionStart != nil
        if needsClock && isWindowEffectivelyVisible {
            TimelineView(.periodic(from: .now, by: 1.0)) { context in
                sidebarStatusRow(now: context.date)
            }
        } else {
            sidebarStatusRow(now: Date())
        }
    }

    private func sidebarStatusRow(now: Date) -> some View {
        HStack(spacing: VGPrimitives.Space.s6) {
            Circle()
                .fill(sidebarStatusTint)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)

            Group {
                if let pauseEnd = vm.pauseEndDate, vm.presentation == .paused {
                    Text(L("Пауза Wi-Fi (%@)", VGFormatters.formatCountdown(until: pauseEnd, now: now) ?? "00:00"))
                        .foregroundStyle(VGTokens.Colors.statusWarning)
                } else {
                    Text(vm.presentation.title)
                        .accessibilityLabel(vm.presentation.title + ". " + vm.protectionDetail)
                        .foregroundStyle(SakugaTheme.ink)
                }
            }
            .font(VGTokens.Typography.captionEmphasis)
            .monospacedDigit()
            .lineLimit(1)

            Spacer(minLength: 0)

            if let start = vm.protectionSessionStart {
                Text(VGFormatters.formatElapsed(since: start, now: now))
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(SakugaTheme.dim)
                    .help(L("Длительность сессии"))
            }
        }
    }

    private var detailColumn: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 0) {
                if !isSidebarVisible {
                    HStack(spacing: VGTokens.Spacing.inlineGap) {
                        Button {
                            withAnimation(VGTokens.Motion.snappy(reduceMotion: reduceMotion)) {
                                isSidebarVisible = true
                            }
                        } label: {
                            Image(systemName: "sidebar.left")
                                .font(VGTokens.Typography.iconMedium)
                        }
                        .buttonStyle(VGIconButtonStyle())
                        .keyboardShortcut("s", modifiers: [.command, .option])
                        .help(L("Показать боковую панель (⌥⌘S)"))
                        .accessibilityLabel(L("Показать боковую панель"))

                        Text("Nukero")
                            .font(VGTokens.Typography.captionStrong)
                            .foregroundStyle(VGTokens.Colors.textSecondary)

                        Spacer()
                        if let notice = vm.updateNotice {
                            updateButton(notice, compact: true)
                        }
                    }
                    .padding(.leading, 78)
                    .padding(.trailing, VGTokens.Spacing.pagePadding)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                    Rectangle()
                        .fill(SakugaTheme.divider)
                        .frame(height: 1.5)
                        .accessibilityHidden(true)
                }

                Group {
                    switch selectedSection {
                    case .dashboard:
                        DashboardView(vm: vm) { tab in
                            diagnosticsTab = tab
                            selectedSection = .diagnostics
                        }
                    case .apps:
                        AppsManagementView(vm: vm) { selectSection(.websites) }
                    case .websites:
                        WebsitesManagementView(vm: vm)
                    case .traffic:
                        TrafficMonitorView(vm: vm) { selectSection(.apps) }
                    case .server:
                        ServerConfigView(vm: vm)
                    case .diagnostics:
                        DiagnosticsView(vm: vm, initialTab: diagnosticsTab)
                    case .settings:
                        SettingsView(vm: vm, openUpdates: { showingUpdateSheet = true }, openOnboarding: { showingOnboarding = true })
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            // Floating Toast (offset above VGUnsavedChangesBar when visible)
            if let toast = vm.toastMessage {
                ToastView(message: toast, isError: vm.toastIsError)
                    .padding(.bottom, vm.hasUnappliedChanges ? 76 : VGTokens.Spacing.sectionGap)
                    .transition(VGTokens.Motion.toastTransition(reduceMotion: reduceMotion))
            }
        }
        .animation(VGTokens.Motion.snappy(reduceMotion: reduceMotion), value: vm.toastMessage)
        .animation(VGTokens.Motion.snappy(reduceMotion: reduceMotion), value: vm.hasUnappliedChanges)
    }

    /// While the window is visually visible and protection is on, keep the `/connections` stream
    /// for the Overview's session ledger (the Traffic Monitor view adds its own demand on top).
    private func syncSessionLedgerMonitoring() {
        let monitor = TrafficMonitorService.shared
        if vm.isProtectionActive && isWindowEffectivelyVisible {
            if let url = vm.status.clashApiUrl, let secret = vm.status.clashApiSecret {
                monitor.configure(url: url, secret: secret)
            }
            monitor.startMonitoring(owner: "window")
        } else {
            monitor.stopMonitoring(owner: "window")
        }
    }

    private func consumePendingDeepLink() {
        let busy = pendingDeepLink != nil || pendingRulesLink != nil || showingUpdateSheet || showingOnboarding || Self.isAnyModalOnScreen()
        switch AppDelegate.deepLinkInbox.take(isBusy: busy) {
        case .none:
            return
        case .present(let url):
            guard let parsed = DeepLinkParser.parse(url) else {
                vm.showToast(L("Ссылка Nukero не распознана"), isError: true)
                return
            }
            if case .rules(let link) = parsed {
                pendingRulesLink = RulesLinkItem(link: link)
                selectedSection = .websites
                return
            }
            deepLinkSendHwid = false
            pendingDeepLink = parsed
            selectedSection = .server
        case .discardedBusy:
            vm.showToast(L("Ссылка проигнорирована: сначала закройте открытое окно и откройте ссылку снова"), isError: true)
        case .discardedStale:
            vm.showToast(L("Ссылка устарела и проигнорирована: откройте её снова"), isError: true)
        }
    }

    /// Any sheet (including ones owned by child views) or app-modal panel currently shown.
    private static func isAnyModalOnScreen() -> Bool {
        NSApp.modalWindow != nil || NSApp.windows.contains { $0.isVisible && $0.attachedSheet != nil }
    }

    @ViewBuilder
    private func deepLinkConfirmationSheet(_ payload: DeepLinkPayload) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "link.badge.plus")
                    .font(VGTokens.Typography.iconMedium)
                    .foregroundStyle(VGTokens.Colors.accentPrimary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Импорт по ссылке"))
                        .font(VGTokens.Typography.sheetTitle)
                    Text(payload.displayHost)
                        .font(VGTokens.Typography.monoCaption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
            }

            switch payload {
            case .subscription(let url, let host):
                Text(L("Добавить подписку с хоста «%@»?", host))
                    .font(VGTokens.Typography.body)
                SakugaCheckbox(isChecked: $deepLinkSendHwid, label: L("Передавать HWID устройства (для панелей с лимитом устройств)"))
                    .font(VGTokens.Typography.caption)
                HStack {
                    SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) {
                        pendingDeepLink = nil
                    }
                    Spacer()
                    SakugaButton(L("Добавить подписку"), variant: .primary, impact: .high, compact: true) {
                        let sendHwid = deepLinkSendHwid
                        pendingDeepLink = nil
                        Task { _ = await vm.importSubscription(url: url, sendHwid: sendHwid) }
                    }
                }
            case .server(let text, let format, let host):
                Text(L("Добавить профиль (%@) с хоста «%@»?", format.title, host))
                    .font(VGTokens.Typography.body)
                HStack {
                    SakugaButton(L("Отмена"), variant: .secondary, impact: .light, compact: true) {
                        pendingDeepLink = nil
                    }
                    Spacer()
                    SakugaButton(L("Добавить"), variant: .primary, impact: .high, compact: true) {
                        pendingDeepLink = nil
                        Task { _ = await vm.importServer(text: text, activateImmediately: false) }
                    }
                }
            case .rules:
                // Routed to `RuleProfileImportSheet` in `consumePendingDeepLink`; never shown here.
                EmptyView()
            }
        }
        .padding(VGTokens.Spacing.sheetPadding)
        .frame(width: 440)
        .background(SakugaTheme.background)
    }
}

/// Identifiable wrapper so a rules link can drive `.sakugaSheet(item:)`.
struct RulesLinkItem: Identifiable, Equatable {
    let link: String
    var id: String { link }
}
