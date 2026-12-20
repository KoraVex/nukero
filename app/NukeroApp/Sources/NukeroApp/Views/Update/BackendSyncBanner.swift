import SwiftUI

/// Shown when the bundled backend is newer than the installed one: syncs PF/CLI/daemons via Touch ID.
struct BackendSyncBanner: View {
    @Bindable var vm: NukeroViewModel
    var releaseUpdater: GitHubReleaseUpdater = .shared

    var body: some View {
        VGCard(padding: 14, accentBorder: VGTokens.Colors.statusWarning.opacity(0.6)) {
            HStack(spacing: 12) {
                Image(systemName: "wrench.and.screwdriver.fill")
                    .foregroundStyle(VGTokens.Colors.statusWarning)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("Требуется обновление системного бэкенда"))
                        .font(VGTokens.Typography.captionStrong)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                    Text(L("Версия приложения обновилась — синхронизируйте PF/CLI/демоны через Touch ID"))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
                Spacer()
                SakugaButton(
                    L("Обновить (Touch ID)"),
                    variant: .primary,
                    impact: .high,
                    compact: true,
                    isLoading: releaseUpdater.isSyncingBackend
                ) {
                    Task {
                        let ok = await releaseUpdater.installBundledBackendWithTouchID()
                        vm.showToast(ok ? L("Системные компоненты обновлены") : (releaseUpdater.backendInstallError ?? L("Не удалось обновить бэкенд")), isError: !ok)
                    }
                }
                .disabled(releaseUpdater.isSyncingBackend)
            }
        }
    }
}
