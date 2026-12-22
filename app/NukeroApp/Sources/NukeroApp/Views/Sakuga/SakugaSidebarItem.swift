import SwiftUI

/// Sidebar navigation row of `MainContainerView`.
struct SakugaSidebarItem: View {
    let section: NavigationSection
    let isSelected: Bool
    let isCalm: Bool
    /// Short attention badge (e.g. days left on a subscription); `nil` hides it.
    var badge: String? = nil
    let action: (CGRect) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered: Bool = false
    @State private var stageRect = StageFrameBox()

    var body: some View {
        Button {
            action(stageRect.rect)
        } label: {
            HStack(spacing: VGPrimitives.Space.s10) {
                if isSelected {
                    Capsule(style: .continuous)
                        .fill(SakugaTheme.accent)
                        .frame(width: 3.5, height: 16)
                        .accessibilityHidden(true)
                }

                Image(systemName: section.iconName)
                    .font(isSelected ? VGTokens.Typography.iconMedium : VGTokens.Typography.body)
                    .foregroundStyle(isSelected ? SakugaTheme.accentText : (isHovered ? SakugaTheme.ink : SakugaTheme.dim))
                    .frame(width: 18)
                    .accessibilityHidden(true)

                Text(section.title)
                    .font(isSelected ? VGTokens.Typography.tabLabelSelected : VGTokens.Typography.tabLabel)
                    .foregroundStyle(isSelected || isHovered ? SakugaTheme.ink : SakugaTheme.dim)
                    .lineLimit(1)
                    // Longer translations (bold when selected) shrink slightly before truncating.
                    .minimumScaleFactor(0.85)
                    .truncationMode(.tail)

                Spacer(minLength: 0)

                if let badge {
                    Text(badge)
                        .font(VGTokens.Typography.captionEmphasis)
                        .monospacedDigit()
                        .foregroundStyle(SakugaTheme.background)
                        .padding(.horizontal, VGPrimitives.Space.s6)
                        .padding(.vertical, 1)
                        .background(Capsule(style: .continuous).fill(VGTokens.Colors.statusWarning))
                }
            }
            .padding(.horizontal, VGPrimitives.Space.s10)
            .padding(.vertical, VGPrimitives.Space.s8)
            .background(
                RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                        .fill(SakugaTheme.softShadow)
                        .offset(x: 2, y: 3)
                }
            }
            .offset(y: isSelected ? -1 : 0)
            .contentShape(RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(VGTokens.Motion.hover(reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
        .sakugaStageFrame(stageRect)
        .accessibilityLabel(badge.map { "\(section.title), \($0)" } ?? section.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var backgroundColor: Color {
        if isSelected { return SakugaTheme.card }
        if isHovered { return SakugaTheme.surface2 }
        return .clear
    }

    private var borderColor: Color {
        if isSelected { return SakugaTheme.ink }
        if isHovered { return SakugaTheme.ink.opacity(0.35) }
        return .clear
    }

    private var borderWidth: CGFloat {
        if isSelected { return 1.8 }
        if isHovered { return 1.4 }
        return 0
    }
}
