import SwiftUI

/// Close / re-check / install actions of the update sheet. The install button follows the channel
/// that has an update: a GitHub release wins over a local repository rebuild.
struct UpdateSheetFooter: View {
    @Environment(\.dismiss) private var dismiss
    @Bindable var vm: VPNGuardViewModel
    var releaseUpdater: GitHubReleaseUpdater = .shared

    var body: some View {
        HStack(spacing: 10) {
            SakugaButton(L("Закрыть"), variant: .secondary, impact: .light, compact: true) {
                dismiss()
            }
            .keyboardShortcut(.cancelAction)
            .disabled(vm.isUpdatingApp || releaseUpdater.isInstalling)

            Spacer()

            SakugaButton(
                L("Проверить"),
                systemImage: "arrow.clockwise",
                variant: .secondary,
                impact: .medium,
                compact: true,
                isLoading: releaseUpdater.status == .checking || vm.isCheckingUpdates
            ) {
                Task { await AppUpdateSheetView.checkAllChannels(vm: vm, releaseUpdater: releaseUpdater) }
            }
            .disabled(releaseUpdater.status == .checking || releaseUpdater.isInstalling || vm.isUpdatingApp)

            if case .updateAvailable(let release) = releaseUpdater.status {
                SakugaButton(
                    releaseUpdater.isInstalling ? releaseUpdater.installStage.description : L("Скачать и обновить до %@", "\(release.cleanVersion)"),
                    systemImage: "arrow.down.circle.fill",
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: releaseUpdater.isInstalling
                ) {
                    Task { await releaseUpdater.downloadAndInstall(release: release) }
                }
                .disabled(releaseUpdater.isInstalling)
            } else if vm.updateCheckResult?.updateAvailable == true {
                SakugaButton(
                    vm.isUpdatingApp ? L("Обновление…") : L("Установить локальное обновление"),
                    systemImage: "arrow.triangle.2.circlepath",
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: vm.isUpdatingApp
                ) {
                    Task { await vm.triggerAppUpdate(forceApp: false, forceBackend: false) }
                }
                .disabled(vm.isUpdatingApp)
            }
        }
    }
}
