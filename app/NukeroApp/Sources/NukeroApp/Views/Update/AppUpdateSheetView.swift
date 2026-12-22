import SwiftUI

/// Update sheet: GitHub Releases channel and, for development, the local source repository channel.
/// The cards live in their own files in this folder; the sheet owns only layout and disclosure state.
struct AppUpdateSheetView: View {
    @Bindable var vm: NukeroViewModel
    private let releaseUpdater = GitHubReleaseUpdater.shared
    @State private var showDevTools: Bool = false
    @State private var showGitHubEmptyInfo: Bool = false

    /// With no GitHub releases yet, a developer machine shows the local repository as the main channel.
    private var preferLocalChannel: Bool {
        releaseUpdater.status == .noReleasesYet && vm.hasLocalUpdateScript && vm.updateCheckResult != nil
    }

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            VStack(alignment: .leading, spacing: 14) {
                if releaseUpdater.backendSyncNeeded {
                    BackendSyncBanner(vm: vm, releaseUpdater: releaseUpdater)
                }

                if preferLocalChannel {
                    LocalRepoStatusCard(vm: vm)
                    gitHubEmptyDisclosure
                } else {
                    GitHubReleaseCard(releaseUpdater: releaseUpdater)
                    devToolsDisclosure
                }

                if let output = vm.updateLogOutput, !output.isEmpty {
                    updateLog(output)
                }
            }
            .padding(VGTokens.Spacing.sheetPadding)

            Divider().overlay(SakugaTheme.divider)

            UpdateSheetFooter(vm: vm, releaseUpdater: releaseUpdater)
                .padding(VGTokens.Spacing.sheetPadding)
        }
        .frame(width: 580)
        .background(SakugaTheme.background)
        .task {
            if vm.updateNotice == .local { showDevTools = true }
            await Self.checkAllChannels(vm: vm, releaseUpdater: releaseUpdater)
        }
    }

    /// Checks GitHub Releases and, when `update.sh` is available, the local repository.
    static func checkAllChannels(vm: NukeroViewModel, releaseUpdater: GitHubReleaseUpdater) async {
        await releaseUpdater.checkForRelease(silent: false)
        if vm.hasLocalUpdateScript {
            await vm.checkForUpdates()
        }
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("Обновление и обслуживание"))
                    .font(VGTokens.Typography.sheetTitle)
                Text(L("Версия %@ • Проверка релизов GitHub и локальной сборки", "\(releaseUpdater.currentVersion)"))
                    .font(VGTokens.Typography.caption)
                    .monospacedDigit()
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            Spacer()
        }
    }

    private var gitHubEmptyDisclosure: some View {
        VGCard(padding: 14) {
            DisclosureGroup(isExpanded: $showGitHubEmptyInfo) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Релизы на GitHub ещё не опубликованы."))
                        .font(VGTokens.Typography.captionEmphasis)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                    Text(L("Создайте и отправьте тег (например, git tag vX.Y.Z && git push --tags), чтобы активировать автообновление через GitHub Releases."))
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
                .padding(.top, 6)
            } label: {
                disclosureLabel("shippingbox", L("GitHub Releases (релизы не опубликованы)"), titleColor: VGTokens.Colors.textSecondary)
            }
        }
    }

    private var devToolsDisclosure: some View {
        VGCard(padding: 14) {
            DisclosureGroup(isExpanded: $showDevTools) {
                LocalRepoControls(vm: vm)
            } label: {
                HStack(spacing: 8) {
                    disclosureLabel("hammer", L("Локальная пересборка из репозитория (для разработки)"), titleColor: VGTokens.Colors.textPrimary)
                    Spacer()
                    if vm.updateCheckResult?.updateAvailable == true {
                        VGStatusBadge(L("Есть изменения"), tone: .warning)
                    }
                }
            }
        }
    }

    private func disclosureLabel(_ systemImage: String, _ title: String, titleColor: Color) -> some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
                .accessibilityHidden(true)
            Text(title)
                .font(VGTokens.Typography.captionEmphasis)
                .foregroundStyle(titleColor)
        }
    }

    private func updateLog(_ output: String) -> some View {
        ScrollView {
            Text(VGFormatters.stripANSI(output))
                .font(VGTokens.Typography.monoCaption)
                .foregroundStyle(VGTokens.Colors.textPrimary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .textSelection(.enabled)
                .padding(10)
        }
        .frame(height: 100)
        .sakugaSurface(
            cornerRadius: VGTokens.Radius.control,
            borderWidth: 1.5,
            shadowOffset: CGSize(width: 1.5, height: 2),
            backgroundColor: SakugaTheme.surface2
        )
    }
}
