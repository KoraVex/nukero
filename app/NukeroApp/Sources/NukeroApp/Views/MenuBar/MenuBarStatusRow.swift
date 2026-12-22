import AppKit
import SwiftUI

/// Top row of the menu bar window: protection state, power switch, settings and «⋯».
struct MenuBarStatusRow: View {
    @Bindable var vm: NukeroViewModel
    let onOpenSettings: () -> Void

    private let releaseUpdater = GitHubReleaseUpdater.shared
    @AppStorage("showMenuBarTrafficSpeed") private var showMenuBarTrafficSpeed: Bool = false
    @AppStorage(SubscriptionAlertNotifier.enabledKey) private var warnAboutSubscriptionExpiry: Bool = true

    init(vm: NukeroViewModel, onOpenSettings: @escaping () -> Void) {
        self.vm = vm
        self.onOpenSettings = onOpenSettings
    }

    private var hasUpdate: Bool {
        vm.updateNotice != nil || !releaseUpdater.backendInstalled
    }

    var body: some View {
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

            Group {
                if let pauseEnd = vm.pauseEndDate, isPaused {
                    TimelineView(.periodic(from: .now, by: 1.0)) { context in
                        let countdown = VGFormatters.formatCountdown(until: pauseEnd, now: context.date) ?? "00:00"
                        Text(L("Пауза %@", "\(countdown)"))
                            .font(VGTokens.Typography.sectionTitle)
                            .monospacedDigit()
                            .foregroundStyle(VGTokens.Colors.statusWarning)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .minimumScaleFactor(0.85)
                            .accessibilityLabel(L("Пауза Wi-Fi %@", "\(countdown)"))
                    }
                } else {
                    Text(vm.presentation.title)
                        .font(VGTokens.Typography.sectionTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                        // «Восстанавливаем туннель» does not fit on one line next to the switch.
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityLabel(vm.presentation.title + ". " + vm.protectionDetail)
                }
            }

            Spacer(minLength: VGPrimitives.Space.s4)

            HStack(spacing: VGPrimitives.Space.s4) {
                if vm.presentation == .unknown {
                    Button { Task { await vm.refreshStatus() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .buttonStyle(VGIconButtonStyle())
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

                HStack(spacing: 0) {
                    settingsButton
                    actionsMenu
                }
            }
        }
        // The glyph sits inside a 28 pt target: pull it out so it ends near the card's edge.
        .padding(.leading, VGPrimitives.Space.s4)
        .padding(.trailing, -VGPrimitives.Space.s4)
    }

    private var settingsButton: some View {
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
    }

    private var actionsMenu: some View {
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
