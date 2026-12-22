import SwiftUI

/// Content of the menu bar window. The parts live next to this file: `MenuBarStatusRow`,
/// `MenuBarServerCard`, `MenuBarServerList`, `MenuBarBanners`; window sizing is in `MenuBarWindowAnchor`.
public struct MenuBarExtraView: View {
    @Bindable var vm: NukeroViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode = false

    @State private var isServerListExpanded = false
    @State private var listMounted = false
    @State private var serverSearchQuery = ""
    @State private var offSelectionBannerText: String?

    var onOpenSettings: () -> Void

    public init(vm: NukeroViewModel, onOpenSettings: @escaping () -> Void) {
        self.vm = vm
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        SakugaStageContainer(isPopover: true) {
            VStack(spacing: 0) {
                panelContent
                MenuBarServerList(
                    vm: vm,
                    query: $serverSearchQuery,
                    isExpanded: isServerListExpanded,
                    isMounted: listMounted,
                    onActivated: serverActivated
                )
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
        VStack(spacing: VGPrimitives.Space.s10) {
            MenuBarStatusRow(vm: vm, onOpenSettings: onOpenSettings)

            if vm.isTogglingPower {
                SakugaProgress(label: vm.protectionState == .turningOff ? L("Отключение защиты…") : L("Запуск туннеля…"))
                    .padding(.horizontal, VGPrimitives.Space.s4)
            }

            banners

            MenuBarServerCard(
                vm: vm,
                isExpanded: isServerListExpanded,
                onToggleList: { setExpanded(!isServerListExpanded) },
                onOpenServers: {
                    vm.requestedNavigationSection = .server
                    onOpenSettings()
                }
            )

            if let offNote = offSelectionBannerText, !vm.isKillSwitchArmed {
                Text(offNote)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, VGPrimitives.Space.s4)
            }
        }
    }

    @ViewBuilder private var banners: some View {
        if let toast = vm.toastMessage, vm.toastIsError {
            MenuBarErrorBanner(message: toast, onDismiss: vm.dismissToast)
        }
        if let conflict = vm.status.conflictSummary {
            MenuBarErrorBanner(
                message: vm.isKillSwitchArmed
                    ? L("Конфликт во время работы: %@. Отключите сторонний VPN.", "\(conflict)")
                    : L("Конфликт: %@. Отключите Happ / другой VPN.", "\(conflict)"),
                onDismiss: vm.dismissToast
            )
        }
        if let pauseEnd = vm.pauseEndDate, vm.isPauseActive {
            MenuBarPauseBanner(vm: vm, endDate: pauseEnd)
        }
        if vm.status.needsReconnect == true, let active = vm.activeServer {
            MenuBarReconnectBanner(vm: vm, serverID: active.id)
        }
    }

    private func serverActivated(name: String, wasOff: Bool) {
        if wasOff {
            let note = L("Выбран сервер %@", "\(name)")
            offSelectionBannerText = note
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                if offSelectionBannerText == note { offSelectionBannerText = nil }
            }
        }
        setExpanded(false)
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
}
