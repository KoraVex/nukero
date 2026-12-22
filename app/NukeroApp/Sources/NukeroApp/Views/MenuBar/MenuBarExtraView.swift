import SwiftUI
import AppKit

public struct MenuBarExtraView: View {
    @Bindable var vm: NukeroViewModel
    private let releaseUpdater = GitHubReleaseUpdater.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var isServerListExpanded = false
    @State private var serverSearchQuery = ""
    @State private var offSelectionBannerText: String?
    @State private var listMounted = false
    @AppStorage("sakugaQuietMode") private var quietMode = false
    @AppStorage("showMenuBarTrafficSpeed") private var showMenuBarTrafficSpeed: Bool = false
    @AppStorage(SubscriptionAlertNotifier.enabledKey) private var warnAboutSubscriptionExpiry: Bool = true

    var onOpenSettings: () -> Void

    public init(vm: NukeroViewModel, onOpenSettings: @escaping () -> Void) {
        self.vm = vm
        self.onOpenSettings = onOpenSettings
    }

    private var hasUpdate: Bool {
        vm.updateNotice != nil || !releaseUpdater.backendInstalled
    }

    public var body: some View {
        SakugaStageContainer(isPopover: true) {
            VStack(spacing: 0) {
                panelContent
                serverDisclosure
            }
            .padding(VGPrimitives.Space.s12)
            .sakugaSurface(
                shadowOffset: CGSize(width: 0, height: SakugaTheme.Metrics.compactShadowOffset.height),
                backgroundColor: VGTokens.Colors.backgroundContent
            )
            .padding(.bottom, SakugaTheme.Metrics.compactShadowOffset.height)
            .frame(width: VGComponentTokens.Popover.width)
            .fixedSize(horizontal: false, vertical: true)
        }
        .background(MenuBarWindowAnchor().transaction { $0.animation = nil })
        .onChange(of: vm.servers.count) { _, count in
            if !MenuBarServerListLayout(count: count).hasSearch { serverSearchQuery = "" }
            if count <= 1 { resetDisclosure() }
        }
        .onChange(of: vm.isKillSwitchArmed) { _, armed in
            if armed {
                offSelectionBannerText = nil
            }
        }
        .onAppear {
            vm.setPopoverVisible(true)
        }
        .onDisappear {
            vm.setPopoverVisible(false)
            offSelectionBannerText = nil
            resetDisclosure()
        }
    }

    private var panelContent: some View {
        VStack(spacing: VGTokens.Spacing.inlineGap) {
            statusRow

            if vm.isTogglingPower {
                SakugaProgress(label: vm.protectionState == .turningOff ? L("Отключение защиты…") : L("Запуск туннеля…"))
                    .padding(.horizontal, VGPrimitives.Space.s4)
            }

            // MARK: - Critical Banners (Only when needed)
            if let toast = vm.toastMessage, vm.toastIsError {
                popoverErrorBanner(message: toast)
            }

            if let conflictMsg = vm.status.conflictSummary {
                popoverErrorBanner(
                    message: vm.isKillSwitchArmed
                        ? L("Конфликт во время работы: %@. Отключите сторонний VPN.", "\(conflictMsg)")
                        : L("Конфликт: %@. Отключите Happ / другой VPN.", "\(conflictMsg)")
                )
            }

            if let pauseEnd = vm.pauseEndDate, vm.isPauseActive {
                activePauseBanner(endDate: pauseEnd)
            }

            if vm.status.needsReconnect == true, let active = vm.activeServer {
                VGCard(padding: VGPrimitives.Space.s8, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
                    HStack(spacing: VGPrimitives.Space.s8) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(VGTokens.Typography.captionStrong)
                            .foregroundStyle(VGTokens.Colors.statusWarning)
                        Text(L("Конфиг обновлён"))
                            .font(VGTokens.Typography.caption)
                            .lineLimit(1)
                        Spacer()
                        SakugaButton(L("Переподключить"), variant: .primary, impact: .medium, compact: true) {
                            Task { _ = await vm.activateServer(id: active.id) }
                        }
                        .disabled(vm.activatingServerId != nil)
                    }
                }
            }

            serverDetails
        }
    }

    // MARK: - Protection status

    private var statusRow: some View {
        let isPaused = vm.presentation == .paused
        let isRecovering = vm.isTunnelRecovering
        let tint: Color = vm.isProtectionActive
            ? VGTokens.Colors.statusProtected
            : ((isPaused || isRecovering || vm.presentation.unconfirmed) ? VGTokens.Colors.statusWarning : VGTokens.Colors.statusDanger)

        return HStack(spacing: VGPrimitives.Space.s8) {
            Circle()
                .fill(tint)
                .frame(width: 9, height: 9)
                .overlay(Circle().strokeBorder(SakugaTheme.ink, lineWidth: 1.2))
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                if let pauseEnd = vm.pauseEndDate, isPaused {
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        let countdown = VGFormatters.formatCountdown(until: pauseEnd, now: context.date) ?? "00:00"
                        Text(L("Пауза %@", "\(countdown)"))
                            .font(VGTokens.Typography.cardTitle)
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.statusWarning)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.85)
                            .accessibilityLabel(L("Пауза Wi-Fi %@", "\(countdown)"))
                    }
                } else {
                    Text(statusShortTitle)
                        .font(VGTokens.Typography.cardTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.85)
                        .accessibilityLabel(statusAccessibilityTitle)
                }
            }

            Spacer(minLength: VGPrimitives.Space.s4)

            HStack(spacing: VGPrimitives.Space.s4) {
                if vm.presentation == .unknown {
                    Button { Task { await vm.refreshStatus() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .help(L("Повторить проверку"))
                    .accessibilityLabel(L("Повторить проверку"))
                } else {
                    SakugaToggle(
                        isOn: Binding(
                            get: { vm.isKillSwitchArmed },
                            set: { _ in
                                Task { await vm.toggleProtection() }
                            }
                        ),
                        label: vm.isKillSwitchArmed ? L("Отключить защиту Nukero") : L("Включить защиту Nukero"),
                        fireImpactBurst: true,
                        scale: 0.68
                    )
                    .disabled(vm.isTogglingPause || vm.presentation.unconfirmed)
                    .help(vm.isKillSwitchArmed ? L("Отключить защиту Nukero") : L("Включить защиту Nukero"))
                }

                Button {
                    onOpenSettings()
                } label: {
                    ZStack(alignment: .topTrailing) {
                        Image(systemName: "gearshape")
                            .font(VGTokens.Typography.iconMedium)
                            .accessibilityHidden(true)
                        if hasUpdate {
                            Circle()
                                .fill(VGTokens.Colors.accentPrimary)
                                .frame(width: 6, height: 6)
                                .offset(x: 2, y: -2)
                                .accessibilityHidden(true)
                        }
                    }
                }
                .buttonStyle(VGIconButtonStyle())
                .help(hasUpdate ? L("Настройки (доступно обновление)") : L("Настройки"))
                .accessibilityLabel(hasUpdate ? L("Настройки, доступно обновление") : L("Настройки"))

                SakugaMenuButton {
                    Button(L("Пауза Wi-Fi (5 мин)"), systemImage: "wifi.exclamationmark") {
                        guard CaptivePauseConsent.confirm(seconds: 300) else { return }
                        Task { await vm.pauseForWifi(seconds: 300) }
                    }
                    .disabled(!vm.isProtectionActive || vm.isPauseActive || vm.isTogglingPause || vm.isTogglingPower)

                    Toggle(L("Скорость ↑/↓ в строке меню"), isOn: $showMenuBarTrafficSpeed)

                    Toggle(L("Предупреждать об окончании подписки"), isOn: $warnAboutSubscriptionExpiry)

                    Toggle(L("Глобальный хоткей (%@)", GlobalHotkeyManager.shared.shortcut.display), isOn: Binding(
                        get: { GlobalHotkeyManager.shared.isEnabled },
                        set: { enabled in
                            let ok = GlobalHotkeyManager.shared.setEnabled(enabled)
                            if !ok, let err = GlobalHotkeyManager.shared.lastRegistrationError {
                                vm.showToast(err, isError: true)
                            }
                        }
                    ))

                    Divider().overlay(SakugaTheme.divider)

                    Button(L("Выйти из Nukero"), systemImage: "power", role: .destructive) {
                        NSApp.terminate(nil)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(VGTokens.Typography.iconMedium)
                        .frame(
                            width: VGComponentTokens.Button.minIconHitTarget,
                            height: VGComponentTokens.Button.minIconHitTarget
                        )
                }
                .fixedSize()
                .help(L("Дополнительные действия"))
                .accessibilityLabel(L("Дополнительные действия"))
            }
        }
    }

    private var statusShortTitle: String { vm.presentation.title }
    private var statusAccessibilityTitle: String { vm.presentation.title + ". " + vm.protectionDetail }

    // MARK: - Server and exit address

    private var serverDetails: some View {
        let canExpandServers = vm.servers.count > 1
        let activeName = vm.displayedActiveServerName ?? L("Сервер не выбран")
        let location = vm.isProtectionActive ? NukeroViewModel.splitExitLocation(vm.status.exitLocation) : nil

        let profile = vm.status.activeServerId.flatMap { id in vm.servers.first { $0.id == id } }
            ?? (vm.activeServer?.name == activeName ? vm.activeServer : nil)
        let header = MenuBarServerHeader(name: activeName, protocolName: profile?.protocol)

        return VStack(alignment: .leading, spacing: VGPrimitives.Space.s4) {
            Button {
                if canExpandServers {
                    setExpanded(!isServerListExpanded)
                } else {
                    vm.requestedNavigationSection = .server
                    onOpenSettings()
                }
            } label: {
                HStack(spacing: VGPrimitives.Space.s8) {
                    Text(header.name)
                        .font(VGTokens.Typography.cardTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.85)

                    Spacer(minLength: VGPrimitives.Space.s4)

                    if let label = header.protocolLabel {
                        Text(label)
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .fixedSize()
                    }
                    if canExpandServers {
                        Image(systemName: "chevron.down")
                            .rotationEffect(.degrees(isServerListExpanded ? 180 : 0))
                            .font(VGTokens.Typography.iconSmall)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .accessibilityHidden(true)
                    }
                }
                .frame(minHeight: VGPrimitives.Space.s24)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(canExpandServers
                ? L("Сервер: %@. Нажмите, чтобы выбрать другой сервер", "\(activeName)")
                : L("Сервер: %@. Открыть настройки серверов", "\(activeName)"))

            // Exit IP + location. The row stays in place while protection is on — with the IP,
            // a lookup in progress, or a note that it is unknown — so the card does not jump.
            if vm.isProtectionActive {
                Group {
                    if let ip = vm.status.exitIp, !ip.isEmpty {
                        HStack(spacing: VGPrimitives.Space.s4) {
                            Text(ip)
                                .font(VGTokens.Typography.monoCaptionEmphasis)
                                .monospacedDigit()
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .layoutPriority(2)

                            VGCopyButton(ip, helpText: L("Скопировать выходной IP"))
                                .layoutPriority(2)

                            if let location {
                                Spacer(minLength: VGPrimitives.Space.s6)
                                Text(location.place)
                                    .font(VGTokens.Typography.caption)
                                    .foregroundStyle(VGTokens.Colors.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutPriority(0)
                                    .help(location.org.map { "\(location.place) · \($0)" } ?? location.place)
                            } else {
                                Spacer(minLength: 0)
                            }
                        }
                    } else {
                        HStack(spacing: VGPrimitives.Space.s4) {
                            if vm.isExitIPResolutionPending {
                                SakugaCompactSpinner()
                                    .accessibilityHidden(true)
                                Text(L("Определяем выходной IP…"))
                            } else {
                                Text(L("Выходной IP не определён"))
                            }
                        }
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .lineLimit(1)
                    }
                }
                .frame(minHeight: VGComponentTokens.Button.minIconHitTarget)
            }

            if vm.isProtectionActive && !vm.isPauseActive {
                ConnectionCheckRow()
                    .id(vm.status.activeServerId ?? vm.activeServer?.id)
                    .padding(.top, VGPrimitives.Space.s4)
            }

            if !(vm.isProtectionActive && !(vm.status.exitIp ?? "").isEmpty),
               let offNote = offSelectionBannerText, !vm.isKillSwitchArmed {
                Text(offNote)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private func resetDisclosure() {
        isServerListExpanded = false
        listMounted = false
        serverSearchQuery = ""
    }

    private func setExpanded(_ expanded: Bool) {
        guard expanded != isServerListExpanded else { return }
        // Keep full-size rows behind a moving clip until the last closing frame.
        listMounted = true
        let animation: Animation? = reduceMotion || quietMode ? nil : .smooth(duration: 0.21, extraBounce: 0)
        withAnimation(animation, completionCriteria: .removed) {
            isServerListExpanded = expanded
        } completion: {
            if !expanded && !isServerListExpanded { resetDisclosure() }
        }
    }

    private var serverDisclosure: some View {
        let layout = MenuBarServerListLayout(count: vm.servers.count)
        return VStack(spacing: 0) {
            if listMounted && vm.servers.count > 1 {
                VStack(spacing: MenuBarServerListLayout.gap) {
                    Rectangle().fill(VGTokens.Colors.divider).frame(height: 1)
                    if layout.hasSearch {
                        VGSearchField(L("Поиск серверов…"), text: $serverSearchQuery)
                    }
                    serverList.frame(height: layout.viewportHeight)
                }
                .padding(.top, MenuBarServerListLayout.gap)
                .transition(.identity)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .modifier(DisclosureHeight(animatableData: isServerListExpanded ? layout.height : 0))
        .clipped()
        .allowsHitTesting(isServerListExpanded)
        .accessibilityHidden(!isServerListExpanded)
    }

    @ViewBuilder private var serverList: some View {
        let subNames = Dictionary(uniqueKeysWithValues: vm.subscriptions.map { ($0.id, $0.name) })
        let filtered = ServerListSorting.sort(
            ServerListSorting.filter(vm.servers, query: serverSearchQuery, subscriptionNames: subNames),
            mode: vm.sortMode, latencies: vm.serverLatencies
        )
        if filtered.isEmpty {
            Text(L("Ничего не найдено"))
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
        } else {
            ScrollView {
                LazyVStack(spacing: VGPrimitives.Space.s2) {
                    ForEach(filtered) { server in
                        serverRow(server)
                    }
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
    }

    private func serverRow(_ server: ServerProfile) -> some View {
        let isSwitching = vm.activatingServerId == server.id
        let ping = vm.serverLatencies[server.id]

        return Button {
            guard !server.isActive, vm.activatingServerId == nil else { return }
            let wasOff = !vm.isKillSwitchArmed
            Task {
                let ok = await vm.activateServer(id: server.id)
                if ok {
                    if wasOff {
                        offSelectionBannerText = L("Выбран сервер %@", "\(server.name)")
                        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                            if offSelectionBannerText == L("Выбран сервер %@", "\(server.name)") {
                                offSelectionBannerText = nil
                            }
                        }
                    }
                    setExpanded(false)
                }
            }
        } label: {
            HStack(spacing: VGPrimitives.Space.s8) {
                Text(server.name)
                    .font(server.isActive ? VGTokens.Typography.captionStrong : VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .minimumScaleFactor(0.85)

                if server.isActive {
                    Image(systemName: "checkmark")
                        .font(VGTokens.Typography.iconSmall)
                        .foregroundStyle(VGTokens.Colors.accentPrimary)
                        .accessibilityHidden(true)
                }
                Spacer(minLength: VGPrimitives.Space.s6)

                if isSwitching {
                    SakugaCompactSpinner()
                } else if let ping, let ms = ping.latencyMs, ping.reachable {
                    Text(L("%@ мс", "\(ms)"))
                        .font(VGTokens.Typography.monoCaption)
                        .monospacedDigit()
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, VGPrimitives.Space.s8)
            .padding(.vertical, VGPrimitives.Space.s4)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: MenuBarServerListLayout.rowHeight)
            .background(
                RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                    .fill(server.isActive ? VGTokens.Colors.surfaceLevel2 : .clear)
            )
            .vgHoverRow(cornerRadius: VGTokens.Radius.control)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(vm.activatingServerId != nil)
        .accessibilityLabel(server.isActive ? L("%@, активный", "\(server.name)") : server.name)
    }

    // MARK: - Critical Banners

    private func popoverErrorBanner(message: String) -> some View {
        VGCard(padding: VGPrimitives.Space.s10, accentBorder: VGTokens.Colors.statusDanger.opacity(0.6)) {
            HStack(alignment: .top, spacing: VGPrimitives.Space.s8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(VGTokens.Colors.statusDanger)
                    .padding(.top, 1)
                    .accessibilityHidden(true)

                Text(message)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(3)
                    .truncationMode(.tail)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(message)

                Spacer(minLength: VGPrimitives.Space.s4)

                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(message, forType: .string)
                } label: {
                    Image(systemName: "doc.on.doc")
                        .font(VGTokens.Typography.caption)
                }
                .buttonStyle(VGIconButtonStyle())
                .help(L("Скопировать текст ошибки"))
                .accessibilityLabel(L("Скопировать текст ошибки"))

                Button {
                    vm.dismissToast()
                } label: {
                    Image(systemName: "xmark")
                        .font(VGTokens.Typography.caption)
                }
                .buttonStyle(VGIconButtonStyle())
                .help(L("Закрыть уведомление"))
                .accessibilityLabel(L("Закрыть уведомление об ошибке"))
            }
        }
    }

    private func activePauseBanner(endDate: Date) -> some View {
        VGCard(padding: VGPrimitives.Space.s10, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s8) {
                HStack(spacing: VGPrimitives.Space.s8) {
                    Image(systemName: "wifi.exclamationmark")
                        .font(VGTokens.Typography.captionStrong)
                        .foregroundStyle(VGTokens.Colors.statusWarning)
                        .accessibilityHidden(true)

                    Text(L("Авторизация Wi-Fi"))
                        .font(VGTokens.Typography.captionStrong)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    Spacer()

                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        Text(VGFormatters.formatCountdown(until: endDate, now: context.date) ?? "00:00")
                            .font(VGTokens.Typography.monoCaptionEmphasis)
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.statusWarning)
                    }
                }

                SakugaButton(L("Вернуть защиту"), variant: .protected, impact: .high, fullWidth: true, compact: true) {
                    Task { await vm.resumeFromPauseNow() }
                }
                .disabled(vm.isTogglingPause)
            }
        }
    }
}

// AppKit queries the hosting view's fitting size while tracking clicks. Expose the
// interpolated height to layout instead of the final height of an animated frame.
private struct DisclosureHeight: AnimatableModifier {
    var animatableData: CGFloat

    func body(content: Content) -> some View {
        content.frame(height: max(0, animatableData.rounded()), alignment: .top)
    }
}

struct MenuBarServerHeader {
    let name: String
    let protocolLabel: String?

    init(name: String, protocolName: String?) {
        let label = protocolName.map(VGFormatters.formatProtocol) ?? ""
        let suffix = " (\(label))"
        if !label.isEmpty, name.count > suffix.count, name.hasSuffix(suffix) {
            self.name = String(name.dropLast(suffix.count))
            protocolLabel = label
        } else {
            self.name = name
            protocolLabel = label.isEmpty || name.localizedCaseInsensitiveContains(label) ? nil : label
        }
    }
}

struct MenuBarServerListLayout {
    static let rowHeight: CGFloat = 30
    static let gap = VGPrimitives.Space.s8
    let count: Int
    var hasSearch: Bool { count > 10 }
    // Reserve the viewport from the unfiltered count so typing never resizes the window.
    var viewportHeight: CGFloat {
        min(200, CGFloat(count) * Self.rowHeight + CGFloat(max(0, count - 1)) * VGPrimitives.Space.s2)
    }
    var height: CGFloat {
        1 + 2 * Self.gap + viewportHeight + (hasSearch ? VGPrimitives.Space.s32 + Self.gap : 0)
    }
}

/// Clips the whole MenuBarExtra(.window) content to the card silhouette. SwiftUI paints its own system
/// material behind the content with a smaller corner radius, and no public modifier removes it, so it
/// showed as grey wedges outside the ink outline. The card plus its straight-down hard shadow is exactly
/// one rounded rectangle of the card radius; a layer radius also follows every resize by itself.
enum MenuBarWindowShape {
    static func apply(to contentView: NSView) {
        contentView.wantsLayer = true
        guard let layer = contentView.layer else { return }
        layer.cornerRadius = SakugaTheme.Metrics.cardRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = true
    }
}

/// Pure geometry helper for sizing and anchoring the MenuBarExtra(.window) frame below the menu bar.
enum MenuBarPopoverGeometry {
    static func resolvedContentSize(
        measured: CGSize,
        fitting: CGSize?,
        fixedWidth: CGFloat
    ) -> NSSize? {
        if measured.width > 20, measured.height > 20 {
            return NSSize(width: fixedWidth, height: ceil(measured.height))
        }
        if let fitting, fitting.width > 20, fitting.height > 20 {
            return NSSize(width: fixedWidth, height: ceil(fitting.height))
        }
        return nil
    }

    static func anchoredFrame(
        currentFrame: NSRect,
        targetFrameSize: NSSize,
        anchorMaxY: CGFloat?,
        visibleFrame: NSRect
    ) -> NSRect {
        let targetMaxY = min(anchorMaxY ?? (visibleFrame.maxY - 4), visibleFrame.maxY)
        let newY = max(visibleFrame.minY, targetMaxY - targetFrameSize.height)
        return NSRect(
            x: currentFrame.origin.x,
            y: newY,
            width: targetFrameSize.width,
            height: targetFrameSize.height
        )
    }
}

/// Keeps the MenuBarExtra(.window) top edge pinned below the menu bar and forces the window
/// to shrink/grow to match SwiftUI's measured content size so no stale gaps or wide borders remain.
private struct MenuBarWindowAnchor: NSViewRepresentable {

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AnchorNSView {
        let view = AnchorNSView(frame: .zero)
        view.onWindowOrLayoutChange = { [weak coordinator = context.coordinator, weak view] in
            guard let coordinator, let view else { return }
            coordinator.attach(to: view.window)
            coordinator.targetContentSize = view.frame.size
            coordinator.scheduleReanchor()
        }
        return view
    }

    func updateNSView(_ nsView: AnchorNSView, context: Context) {}

    final class AnchorNSView: NSView {
        var onWindowOrLayoutChange: (() -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowOrLayoutChange?()
        }

        override func setFrameSize(_ newSize: NSSize) {
            let changed = abs(frame.width - newSize.width) > 0.25 || abs(frame.height - newSize.height) > 0.25
            super.setFrameSize(newSize)
            if changed {
                onWindowOrLayoutChange?()
            }
        }
    }

    final class Coordinator {
        private weak var window: NSWindow?
        private var observers: [NSObjectProtocol] = []
        private var anchorMaxY: CGFloat?
        private var lastScreenID: ObjectIdentifier?
        private var isAdjustingFrame = false
        private var pendingReanchor = false
        var targetContentSize: CGSize = .zero

        deinit {
            removeObservers()
        }

        private func removeObservers() {
            for observer in observers {
                NotificationCenter.default.removeObserver(observer)
            }
            observers.removeAll()
        }

        func attach(to window: NSWindow?) {
            guard let window, self.window !== window else { return }
            removeObservers()
            self.window = window
            window.isOpaque = false
            window.backgroundColor = .clear
            clipToCard(window)
            resetAnchor(for: window)

            let nc = NotificationCenter.default
            observers.append(nc.addObserver(
                forName: NSWindow.didResizeNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                self?.scheduleReanchor()
            })
            observers.append(nc.addObserver(
                forName: NSWindow.didBecomeKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let self, let win = self.window else { return }
                win.backgroundColor = .clear
                self.clipToCard(win)
                self.resetAnchor(for: win)
                self.reanchorIfNeeded()
                self.scheduleReanchor()
            })
            observers.append(nc.addObserver(
                forName: NSWindow.didChangeScreenNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                guard let self, let win = self.window else { return }
                self.resetAnchor(for: win)
                self.reanchorIfNeeded()
            })
        }

        private func clipToCard(_ window: NSWindow) {
            guard let contentView = window.contentView else { return }
            MenuBarWindowShape.apply(to: contentView)
            window.invalidateShadow()
        }

        func scheduleReanchor() {
            guard !pendingReanchor else { return }
            pendingReanchor = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.pendingReanchor = false
                self.reanchorIfNeeded()
            }
        }

        private func resetAnchor(for window: NSWindow) {
            let screen = window.screen ?? NSScreen.main
            self.lastScreenID = screen.map { ObjectIdentifier($0) }
            if let visibleMaxY = screen?.visibleFrame.maxY {
                self.anchorMaxY = window.frame.maxY >= visibleMaxY - 20 ? window.frame.maxY : (visibleMaxY - 4)
            } else {
                self.anchorMaxY = window.frame.maxY
            }
        }

        func reanchorIfNeeded() {
            guard !isAdjustingFrame,
                  let window, window.isVisible,
                  let screen = window.screen ?? NSScreen.main else { return }

            let currentScreenID = ObjectIdentifier(screen)
            if lastScreenID != currentScreenID {
                resetAnchor(for: window)
            }

            let visible = screen.visibleFrame
            let frame = window.frame
            var targetFrameSize = frame.size

            let measured = targetContentSize.width > 20 && targetContentSize.height > 20
            let fitting = measured ? nil : window.contentView?.fittingSize
            if let desiredContentSize = MenuBarPopoverGeometry.resolvedContentSize(
                measured: targetContentSize,
                fitting: fitting,
                fixedWidth: VGComponentTokens.Popover.width
            ) {
                let fittedFrameSize = window.frameRect(forContentRect: NSRect(origin: .zero, size: desiredContentSize)).size
                if abs(fittedFrameSize.width - frame.width) > 0.25 || abs(fittedFrameSize.height - frame.height) > 0.25 {
                    targetFrameSize = fittedFrameSize
                }

                // Unlock minSize/contentMinSize if AppKit/NSHostingView cached a larger expanded minimum.
                if window.contentMinSize.width > desiredContentSize.width || window.contentMinSize.height > desiredContentSize.height {
                    window.contentMinSize = NSSize(
                        width: min(window.contentMinSize.width, desiredContentSize.width),
                        height: min(window.contentMinSize.height, desiredContentSize.height)
                    )
                }
            }

            let desired = MenuBarPopoverGeometry.anchoredFrame(
                currentFrame: frame,
                targetFrameSize: targetFrameSize,
                anchorMaxY: anchorMaxY,
                visibleFrame: visible
            )

            if window.minSize.width > desired.width || window.minSize.height > desired.height {
                window.minSize = NSSize(
                    width: min(window.minSize.width, desired.width),
                    height: min(window.minSize.height, desired.height)
                )
            }

            let sizeChanged = abs(desired.width - frame.width) > 0.25 || abs(desired.height - frame.height) > 0.25
            let originChanged = abs(desired.origin.y - frame.origin.y) > 0.25 && (sizeChanged || abs(frame.maxY - min(anchorMaxY ?? (visible.maxY - 4), visible.maxY)) > 2.0)

            if sizeChanged || originChanged {
                isAdjustingFrame = true
                window.setFrame(desired, display: false)
                if sizeChanged { window.invalidateShadow() }
                isAdjustingFrame = false
            }
        }
    }
}

/// «Проверить соединение» in the popover: a `generate_204` round trip through the live tunnel
/// (`ConnectionCheck`). The result stays until the popover closes or the check runs again.
private struct ConnectionCheckRow: View {
    @State private var hovering = false
    @State private var isChecking = false
    @State private var outcome: ConnectionCheck.Outcome?

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VGPrimitives.Space.s8, style: .continuous)
        let title = L("Проверить соединение")
        Button {
            isChecking = true
            outcome = nil
        } label: {
            HStack(spacing: VGPrimitives.Space.s6) {
                if isChecking {
                    SakugaCompactSpinner()
                    Text(L("Проверяем…"))
                } else if let outcome {
                    Image(systemName: outcome.isSuccess ? "checkmark.circle" : "exclamationmark.triangle")
                    Text(Self.describe(outcome)).monospacedDigit()
                    Image(systemName: "arrow.clockwise")
                } else {
                    Label(title, systemImage: "gauge.with.needle")
                }
            }
            .font(VGTokens.Typography.captionStrong)
            .lineLimit(1)
            .minimumScaleFactor(0.85)
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .frame(height: VGPrimitives.Space.s24)
            .background(shape.fill(SakugaTheme.surface2))
            .overlay(shape.fill(SakugaTheme.primary.opacity(hovering ? 0.12 : 0)))
            .overlay(shape.strokeBorder(hovering ? SakugaTheme.effectLine : SakugaTheme.dim.opacity(0.38)))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .disabled(isChecking)
        .accessibilityLabel(title)
        .accessibilityValue(isChecking ? L("Проверяем…") : outcome.map(Self.describe) ?? "")
        .help(L("Запрос через туннель к %@; задержка — второй запрос в том же соединении", PingPreferences.stored().target.title))
        .task(id: isChecking) {
            guard isChecking else { return }
            let result = await ConnectionCheck.run()
            guard !Task.isCancelled else { return }
            outcome = result
            isChecking = false
        }
        .onDisappear {
            isChecking = false
            outcome = nil
        }
    }

    private var tint: Color {
        guard let outcome else { return hovering ? SakugaTheme.ink : SakugaTheme.dim }
        return outcome.isSuccess ? VGTokens.Colors.statusProtected : VGTokens.Colors.statusWarning
    }

    static func describe(_ outcome: ConnectionCheck.Outcome) -> String {
        switch outcome {
        case .ok(let ms): return L("%@ мс", "\(ms)")
        case .timeout: return L("Нет ответа")
        case .proxyUnreachable: return L("Туннель не отвечает")
        case .unexpectedStatus(let code): return L("Ответ %@ вместо 204", "\(code)")
        }
    }
}
