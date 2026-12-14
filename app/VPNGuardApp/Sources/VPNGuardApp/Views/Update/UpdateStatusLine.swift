import SwiftUI

/// Icon + title + optional subtitle row used by every card of the update sheet.
struct UpdateStatusLine: View {
    let presentation: UpdateStatusPresentation

    var body: some View {
        Image(systemName: presentation.systemImage)
            .foregroundStyle(Self.color(for: presentation.tone))
            .accessibilityHidden(true)
        if presentation.isQuiet {
            Text(presentation.title)
                .font(VGTokens.Typography.captionEmphasis)
                .foregroundStyle(VGTokens.Colors.textSecondary)
        } else {
            VStack(alignment: .leading, spacing: 2) {
                Text(presentation.title)
                    .font(VGTokens.Typography.captionStrong)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                if let subtitle = presentation.subtitle {
                    Text(subtitle)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
            }
        }
    }

    static func color(for tone: UpdateStatusTone) -> Color {
        switch tone {
        case .protected: return VGTokens.Colors.statusProtected
        case .accent: return VGTokens.Colors.accentPrimary
        case .warning: return VGTokens.Colors.statusWarning
        case .neutral: return VGTokens.Colors.textSecondary
        }
    }
}
