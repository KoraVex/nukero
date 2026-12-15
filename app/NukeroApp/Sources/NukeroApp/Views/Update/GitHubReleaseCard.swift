import SwiftUI

/// GitHub Releases channel: release status plus download/verify/install progress.
struct GitHubReleaseCard: View {
    var releaseUpdater: GitHubReleaseUpdater = .shared

    var body: some View {
        VGCard(
            padding: 14,
            accentBorder: releaseUpdater.isUpdateAvailable ? VGTokens.Colors.accentPrimary.opacity(0.55) : nil
        ) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    if let presentation = UpdateStatusPresentation.gitHubRelease(releaseUpdater.status) {
                        UpdateStatusLine(presentation: presentation)
                    } else {
                        SakugaProgress(label: L("Проверка релизов на GitHub…"))
                    }
                    Spacer()
                }
                releaseNotesBlock
                installProgress
            }
        }
    }

    @ViewBuilder
    private var releaseNotesBlock: some View {
        if case .updateAvailable(let info) = releaseUpdater.status,
           let notes = info.userFacingReleaseNotes {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("Что нового в v%@", info.cleanVersion))
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                ScrollView {
                    releaseNotesText(notes)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .padding(10)
                }
                .frame(maxHeight: 140)
                .sakugaSurface(
                    cornerRadius: VGTokens.Radius.control,
                    borderWidth: 1,
                    shadowOffset: CGSize(width: 1, height: 1.5),
                    backgroundColor: SakugaTheme.surface2
                )
            }
        }
    }

    private func releaseNotesText(_ notes: String) -> Text {
        if let attributed = try? AttributedString(
            markdown: notes,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            return Text(attributed)
        }
        return Text(notes)
    }

    @ViewBuilder
    private var installProgress: some View {
        switch releaseUpdater.installStage {
        case .idle:
            EmptyView()
        case .failed:
            HStack(spacing: 8) {
                Image(systemName: "xmark.octagon.fill")
                    .foregroundStyle(VGTokens.Colors.statusDanger)
                    .accessibilityHidden(true)
                Text(releaseUpdater.installStage.description)
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(VGTokens.Colors.statusDanger)
            }
        default:
            SakugaProgress(
                progress: releaseUpdater.installStage == .downloading ? releaseUpdater.downloadProgress : nil,
                label: releaseUpdater.downloadNote ?? releaseUpdater.installStage.description
            )
        }
    }
}
