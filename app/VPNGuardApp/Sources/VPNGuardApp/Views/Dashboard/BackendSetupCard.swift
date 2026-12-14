import SwiftUI

/// First-run setup and post-update sync of the privileged backend (PF kill-switch, daemons, CLI).
/// Hidden when the installed backend matches the app bundle.
struct BackendSetupCard: View {
    @Bindable var vm: VPNGuardViewModel
    private let releaseUpdater = GitHubReleaseUpdater.shared

    private enum Mode {
        case firstInstall
        case update
        /// Local repository ahead of the installed backend: `update.sh` installs it.
        case updateFromRepo
    }

    private var mode: Mode? {
        if !releaseUpdater.backendInstalled { return .firstInstall }
        if releaseUpdater.backendSyncNeeded { return .update }
        if vm.repoBackendUpdateNeeded { return .updateFromRepo }
        return nil
    }

    private var isBusy: Bool { releaseUpdater.isSyncingBackend || vm.isUpdatingApp }

    var body: some View {
        if let mode {
            VGCard(padding: VGTokens.Spacing.cardPadding, accentBorder: VGTokens.Colors.accentPrimary.opacity(0.6)) {
                VStack(alignment: .leading, spacing: VGTokens.Spacing.inlineGap) {
                    HStack(alignment: .top, spacing: VGPrimitives.Space.s10) {
                        Image(systemName: mode == .firstInstall ? "shield.lefthalf.filled.badge.checkmark" : "wrench.and.screwdriver.fill")
                            .font(.title2)
                            .foregroundStyle(VGTokens.Colors.accentPrimary)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: VGPrimitives.Space.s4) {
                            Text(mode == .firstInstall ? L("Установите системные компоненты") : L("Обновите системные компоненты"))
                                .font(VGTokens.Typography.bodyEmphasis)
                                .foregroundStyle(VGTokens.Colors.textPrimary)
                            Text(description(for: mode))
                                .font(VGTokens.Typography.caption)
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: VGTokens.Spacing.inlineGap)
                    }

                    if let error = releaseUpdater.backendInstallError {
                        Text(error)
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.statusDanger)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    HStack(spacing: VGTokens.Spacing.inlineGap) {
                        Spacer()
                        if mode == .updateFromRepo {
                            SakugaButton(
                                L("Обновить (Touch ID)"),
                                variant: .primary,
                                impact: .high,
                                compact: true,
                                isLoading: vm.isUpdatingApp
                            ) {
                                Task { await vm.triggerAppUpdate() }
                            }
                            .disabled(isBusy)
                        } else if releaseUpdater.canInstallBundledBackend {
                            SakugaButton(
                                mode == .firstInstall ? L("Установить (Touch ID)") : L("Обновить (Touch ID)"),
                                variant: .primary,
                                impact: .high,
                                compact: true,
                                isLoading: releaseUpdater.isSyncingBackend
                            ) {
                                Task {
                                    let ok = await releaseUpdater.installBundledBackendWithTouchID()
                                    if ok {
                                        vm.showToast(L("Системные компоненты установлены"), isError: false)
                                        await vm.refreshStatus(fast: false)
                                    }
                                }
                            }
                            .disabled(isBusy)
                        } else {
                            Text(L("Сборка без встроенного установщика: выполните sudo ./install.sh из репозитория."))
                                .font(VGTokens.Typography.caption)
                                .foregroundStyle(VGTokens.Colors.textSecondary)
                        }
                    }
                }
            }
        }
    }

    private func description(for mode: Mode) -> String {
        switch mode {
        case .firstInstall:
            return L("Один раз установим Kill-Switch (PF), туннель sing-box, Xray и консольную утилиту. Потребуется пароль или Touch ID администратора.")
        case .update:
            return L("Приложение обновилось — синхронизируйте Kill-Switch, демоны и CLI с новой версией. Потребуется Touch ID.")
        case .updateFromRepo:
            return L("Системные компоненты отстают от локального репозитория — обновим их через update.sh. Потребуется Touch ID.")
        }
    }
}
