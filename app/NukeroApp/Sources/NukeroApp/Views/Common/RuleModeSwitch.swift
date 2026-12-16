import SwiftUI

/// Slim three-way switch: the chosen mode reads by colour (green tunnel, amber direct, red block).
/// `selection == nil` is a paused rule: nothing is chosen and the outline is dashed.
struct RuleModeSwitch: View {
    let selection: RuleAction?
    let subject: String
    let onSelect: (RuleAction) -> Void

    @Namespace private var thumb
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    static func tint(_ action: RuleAction) -> Color {
        switch action {
        case .proxy: return VGTokens.Colors.statusProtected
        case .direct: return VGTokens.Colors.statusWarning
        case .block: return VGTokens.Colors.statusDanger
        }
    }

    var body: some View {
        HStack(spacing: 0) {
            ForEach(RuleAction.allCases) { action in
                let isOn = selection == action
                Button {
                    withAnimation(quietMode || reduceMotion ? .easeInOut(duration: 0.12) : .spring(response: 0.3, dampingFraction: 0.62)) {
                        onSelect(action)
                    }
                } label: {
                    Text(action.displayName)
                        .font(.system(size: 12, weight: isOn ? .heavy : .semibold, design: .rounded))
                        .foregroundStyle(isOn ? Self.tint(action) : SakugaTheme.dim)
                        .padding(.horizontal, 10)
                        .frame(height: 24)
                        .background {
                            if isOn {
                                Capsule()
                                    .fill(Self.tint(action).opacity(0.18))
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(action.displayName)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
        .padding(2)
        .overlay(
            Capsule().strokeBorder(SakugaTheme.divider, style: StrokeStyle(lineWidth: 1.5, dash: selection == nil ? [4, 3] : []))
        )
        .fixedSize()
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Режим для %@", subject))
    }
}

/// Bottom toast after a change that was applied at once: what changed and «Отменить» (⌘Z).
struct RuleUndoToast: View {
    let text: String
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            Text(text)
                .font(VGTokens.Typography.bodyEmphasis)
                .foregroundStyle(SakugaTheme.ink)
                .lineLimit(1)
            Button(L("Отменить"), action: onUndo)
                .buttonStyle(.plain)
                .font(VGTokens.Typography.bodyEmphasis.weight(.heavy))
                .foregroundStyle(SakugaTheme.accentText)
                .keyboardShortcut("z", modifiers: .command)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(SakugaTheme.card))
        .overlay(RoundedRectangle(cornerRadius: 13, style: .continuous).strokeBorder(SakugaTheme.ink, lineWidth: 2))
        .background(RoundedRectangle(cornerRadius: 13, style: .continuous).fill(SakugaTheme.softShadow).offset(x: 4, y: 5))
        .padding(.bottom, 18)
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .accessibilityElement(children: .contain)
    }
}
