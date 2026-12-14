import SwiftUI
import AppKit

/// Local source repository channel as the primary card (shown when GitHub has no releases yet).
struct LocalRepoStatusCard: View {
    @Bindable var vm: VPNGuardViewModel

    var body: some View {
        VGCard(
            padding: 14,
            accentBorder: vm.updateCheckResult?.updateAvailable == true ? VGTokens.Colors.accentPrimary.opacity(0.55) : nil
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    UpdateStatusLine(presentation: .localRepo(vm.updateCheckResult))
                    Spacer()
                }
                LocalRepoControls(vm: vm)
            }
        }
    }
}

/// Repository path picker, component badges and rebuild/reinstall actions for `update.sh`.
struct LocalRepoControls: View {
    @Bindable var vm: VPNGuardViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(vm.sourceRepoPath)
                    .font(VGTokens.Typography.monoCaption)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(SakugaTheme.surface2, in: RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                            .strokeBorder(SakugaTheme.ink.opacity(0.35), lineWidth: 1.2)
                    )

                SakugaButton(L("Выбрать…"), variant: .secondary, impact: .light, compact: true) {
                    chooseRepoFolder()
                }
                .disabled(vm.isUpdatingApp)

                SakugaButton(
                    L("Обновить"),
                    systemImage: "arrow.clockwise",
                    variant: .secondary,
                    impact: .light,
                    compact: true,
                    isLoading: vm.isCheckingUpdates
                ) {
                    Task { await vm.checkForUpdates() }
                }
                .disabled(vm.isCheckingUpdates || vm.isUpdatingApp)
            }
            .padding(.top, 4)

            if let check = vm.updateCheckResult {
                HStack(spacing: 8) {
                    VGStatusBadge(
                        check.frontendUpdateNeeded ? L("Приложение: изменено") : L("Приложение: актуально"),
                        tone: check.frontendUpdateNeeded ? .warning : .protected
                    )
                    VGStatusBadge(
                        check.backendUpdateNeeded ? L("Бэкенд: нужен Touch ID") : L("Бэкенд: актуален"),
                        tone: check.backendUpdateNeeded ? .warning : .protected
                    )
                    if check.fetchFailed == true {
                        VGStatusBadge(L("git fetch: ошибка сети"), tone: .warning)
                    } else if !check.headCommit.isEmpty {
                        VGStatusBadge("HEAD \(check.headCommit)", tone: .neutral)
                    }
                }
            }

            HStack(spacing: 8) {
                SakugaButton(
                    L("Переустановить демоны (Touch ID)"),
                    systemImage: "wrench.and.screwdriver",
                    variant: .secondary,
                    impact: .medium,
                    compact: true
                ) {
                    Task { await vm.triggerAppUpdate(forceApp: false, forceBackend: true) }
                }
                .disabled(vm.isUpdatingApp)

                Spacer()

                SakugaButton(L("Пересобрать локально"), variant: .secondary, impact: .medium, compact: true) {
                    Task { await vm.triggerAppUpdate(forceApp: true, forceBackend: false) }
                }
                .disabled(vm.isUpdatingApp)
            }
        }
    }

    private func chooseRepoFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: vm.sourceRepoPath)
        if panel.runModal() == .OK, let url = panel.url {
            vm.setSourceRepoPath(url.path)
            Task { await vm.checkForUpdates() }
        }
    }
}
