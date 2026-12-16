import SwiftUI
import AppKit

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
    @State private var languageChoice: AppLanguage = L10n.preference
    @State private var showingLanguageRestart: Bool = false
    @State private var pendingDeepLink: DeepLinkPayload? = nil
    @State private var showingHotkeySettings: Bool = false
    @State private var deepLinkSendHwid: Bool = false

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
            .onAppear {
                vm.setControlCenterVisible(true)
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
                vm.setControlCenterVisible(false)
                TrafficMonitorService.shared.stopMonitoring()
            }
            .onReceive(NotificationCenter.default.publisher(for: .nukeroDeepLinkReceived)) { _ in
                consumePendingDeepLink()
            }
            .sheet(item: $pendingDeepLink) { payload in
                deepLinkConfirmationSheet(payload)
            }
            .sheet(isPresented: $showingUpdateSheet) {
                AppUpdateSheetView(vm: vm)
            }
            .sheet(isPresented: $showingOnboarding) {
                OnboardingView(vm: vm)
            }
            .sheet(isPresented: $vm.showingFeedbackSheet) {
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

            // Sakuga Sidebar Navigation
            ScrollView(.vertical, showsIndicators: false) {
                VStack(spacing: VGPrimitives.Space.s6) {
                    ForEach(Array(NavigationSection.allCases.enumerated()), id: \.element.id) { index, section in
                        SakugaSidebarItem(
                            section: section,
                            isSelected: selectedSection == section,
                            isCalm: isCalm
                        ) { rect in
                            guard selectedSection != section else { return }
                            let oldIndex = NavigationSection.allCases.firstIndex(of: selectedSection) ?? 0
                            let dir: CGFloat = index >= oldIndex ? 1 : -1
                            withAnimation(isCalm ? .easeInOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.65)) {
                                diagnosticsTab = .audit
                                selectedSection = section
                            }
                            if !isCalm {
                                fx?.triggerTabLand(rect: rect, direction: dir)
                            }
                        }
                    }
                }
                .padding(.horizontal, VGPrimitives.Space.s12)
                .padding(.vertical, VGPrimitives.Space.s12)
            }

            Spacer(minLength: 0)

            Rectangle()
                .fill(SakugaTheme.divider)
                .frame(height: 1.5)
                .padding(.horizontal, VGPrimitives.Space.s14)
                .accessibilityHidden(true)

            // Sidebar Footer: Status + Launch at Login + Updates
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s10) {
                HStack(spacing: VGPrimitives.Space.s6) {
                    Circle()
                        .fill(vm.isProtectionActive ? VGTokens.Colors.statusProtected : ((vm.isPauseActive || vm.isTunnelRecovering) ? VGTokens.Colors.statusWarning : VGTokens.Colors.statusDanger))
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)

                    if let pauseEnd = vm.pauseEndDate, vm.isPauseActive {
                        TimelineView(.periodic(from: .now, by: 1.0)) { context in
                            let countdown = VGFormatters.formatCountdown(until: pauseEnd, now: context.date) ?? "00:00"
                            Text(L("Пауза Wi-Fi (%@)", "\(countdown)"))
                                .font(VGTokens.Typography.captionEmphasis)
                                .monospacedDigit()
                                .foregroundStyle(VGTokens.Colors.statusWarning)
                        }
                    } else if vm.isTunnelRecovering {
                        Text(L("Kill-Switch активен"))
                            .font(VGTokens.Typography.captionEmphasis)
                            .foregroundStyle(VGTokens.Colors.statusWarning)
                    } else {
                        Text(vm.isProtectionActive ? L("Защита активна") : L("Защита отключена"))
                            .font(VGTokens.Typography.captionEmphasis)
                            .foregroundStyle(VGTokens.Colors.textPrimary)
                    }
                    Spacer()
                }

                DisclosureGroup {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            SakugaCheckbox(
                                isChecked: Binding(
                                    get: { vm.launchAtLogin },
                                    set: { vm.setLaunchAtLogin($0) }
                                ),
                                label: L("Запуск при входе"),
                                lightMode: true
                            )

                            SakugaCheckbox(
                                isChecked: $quietMode,
                                label: L("Тихий режим"),
                                lightMode: true
                            )
                            .help(L("Отключить анимационные эффекты и манга-надписи"))

                            Button {
                                showingHotkeySettings = true
                            } label: {
                                HStack(spacing: VGPrimitives.Space.s6) {
                                    Image(systemName: "keyboard")
                                        .font(VGTokens.Typography.caption)
                                        .accessibilityHidden(true)
                                    Text(GlobalHotkeyManager.shared.isEnabled
                                        ? L("Хоткей: %@", GlobalHotkeyManager.shared.shortcut.display)
                                        : L("Хоткей: выключен"))
                                        .font(VGTokens.Typography.caption)
                                    Spacer()
                                }
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .sheet(isPresented: $showingHotkeySettings) {
                                HotkeySettingsSheet(vm: vm)
                            }

                            Menu {
                                ForEach(AppLanguage.allCases) { language in
                                    Button {
                                        guard language != languageChoice else { return }
                                        languageChoice = language
                                        L10n.setPreference(language)
                                        showingLanguageRestart = true
                                    } label: {
                                        if language == languageChoice {
                                            Label(language.menuTitle, systemImage: "checkmark")
                                        } else {
                                            Text(language.menuTitle)
                                        }
                                    }
                                }
                            } label: {
                                HStack(spacing: VGPrimitives.Space.s6) {
                                    Image(systemName: "globe")
                                        .font(VGTokens.Typography.caption)
                                        .accessibilityHidden(true)
                                    Text(L("Язык: %@", languageChoice.menuTitle))
                                        .font(VGTokens.Typography.caption)
                                    Spacer()
                                }
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel(L("Язык интерфейса"))
                            .alert(L("Перезапустить Nukero?"), isPresented: $showingLanguageRestart) {
                                Button(L("Перезапустить")) { AppRelauncher.relaunch() }
                                Button(L("Позже"), role: .cancel) {}
                            } message: {
                                Text(L("Язык интерфейса сменится после перезапуска приложения. Защита при этом не прерывается."))
                            }

                            Button {
                                vm.showingFeedbackSheet = true
                            } label: {
                                HStack(spacing: VGPrimitives.Space.s6) {
                                    Image(systemName: "star.bubble")
                                        .font(VGTokens.Typography.caption)
                                        .accessibilityHidden(true)
                                    Text(L("Оценить и написать отзыв"))
                                        .font(VGTokens.Typography.caption)
                                    Spacer()
                                }
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(3)
                    }
                    .frame(maxHeight: 152)
                } label: {
                    Label(L("Настройки"), systemImage: "gearshape")
                }
                .disclosureGroupStyle(SakugaDisclosureStyle())

                let hasUpdate = releaseUpdater.isUpdateAvailable || releaseUpdater.backendSyncNeeded || vm.repoBackendUpdateNeeded || (vm.updateCheckResult?.updateAvailable == true)
                Button {
                    showingUpdateSheet = true
                } label: {
                    HStack(spacing: VGPrimitives.Space.s6) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(VGTokens.Typography.caption)
                            .accessibilityHidden(true)
                        Text(hasUpdate ? L("Доступно обновление") : L("Обновления"))
                            .font(hasUpdate ? VGTokens.Typography.captionEmphasis : VGTokens.Typography.caption)
                        Spacer()
                        if hasUpdate {
                            Circle()
                                .fill(VGTokens.Colors.accentPrimary)
                                .frame(width: 7, height: 7)
                                .accessibilityHidden(true)
                        }
                    }
                    .foregroundStyle(hasUpdate ? VGTokens.Colors.textPrimary : VGTokens.Colors.textSecondary)
                    .padding(.horizontal, VGTokens.Spacing.inlineGap)
                    .padding(.vertical, VGPrimitives.Space.s6)
                }
                .buttonStyle(VGSurfaceButtonStyle(isHighlighted: hasUpdate, highlightTint: VGTokens.Colors.accentPrimary))
            }
            .padding(VGPrimitives.Space.s14)
            .frame(maxWidth: .infinity, alignment: .leading)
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
                        AppsManagementView(vm: vm)
                    case .websites:
                        WebsitesManagementView(vm: vm)
                    case .traffic:
                        TrafficMonitorView(vm: vm)
                    case .server:
                        ServerConfigView(vm: vm)
                    case .diagnostics:
                        DiagnosticsView(vm: vm, initialTab: diagnosticsTab)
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

    private func consumePendingDeepLink() {
        let busy = pendingDeepLink != nil || showingUpdateSheet || showingOnboarding || Self.isAnyModalOnScreen()
        switch AppDelegate.deepLinkInbox.take(isBusy: busy) {
        case .none:
            return
        case .present(let url):
            guard let parsed = DeepLinkParser.parse(url) else {
                vm.showToast(L("Ссылка Nukero не распознана"), isError: true)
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
            }
        }
        .padding(VGTokens.Spacing.sheetPadding)
        .frame(width: 440)
        .background(SakugaTheme.background)
    }
}
