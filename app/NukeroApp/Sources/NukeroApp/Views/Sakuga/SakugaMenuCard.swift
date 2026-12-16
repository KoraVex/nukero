import SwiftUI

// The in-app menu card: a paper card that unrolls like a scroll from its trigger.
// Used by the rule profile pill and the Traffic Monitor's ⋯ menus instead of a native NSMenu.

/// Unrolls a card from its top edge like a scroll: only the top `progress` of it shows, and a roller
/// rides the lower edge, thinning away as it settles. Animatable, so every frame of a spring is drawn.
struct SakugaScrollUnfurl: ViewModifier, Animatable {
    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        let p = min(max(progress, 0), 1)
        content
            .mask(alignment: .top) {
                GeometryReader { g in
                    // Extra room on the sides and below for the border shadow.
                    Rectangle()
                        .frame(width: g.size.width + 16, height: max(0, (g.size.height + 10) * p))
                        .offset(x: -4)
                }
            }
            .overlay(alignment: .top) {
                GeometryReader { g in
                    let thickness = 12 * min(1, (1 - p) * 5)
                    if thickness > 0.5 {
                        Capsule()
                            .fill(SakugaTheme.card)
                            .overlay(Capsule().strokeBorder(SakugaTheme.ink, lineWidth: 2))
                            .overlay(
                                Capsule()
                                    .fill(SakugaTheme.softShadow)
                                    .frame(height: thickness * 0.3)
                                    .offset(y: thickness * 0.2)
                            )
                            .frame(width: g.size.width + 8, height: thickness)
                            .offset(x: -4, y: g.size.height * p - thickness / 2)
                            .allowsHitTesting(false)
                    }
                }
            }
            .allowsHitTesting(p > 0.95)
    }
}

extension View {
    /// Card chrome for a menu: ink border, soft offset shadow and, when `notchTrailing` is set,
    /// a notch at that distance from the trailing edge pointing up at the trigger.
    func sakugaMenuCard(width: CGFloat, notchTrailing: CGFloat? = nil) -> some View {
        self
            .padding(.vertical, 6)
            .frame(width: width, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(SakugaTheme.card))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(SakugaTheme.ink, lineWidth: 2))
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(SakugaTheme.softShadow).offset(x: 4, y: 5))
            .overlay(alignment: .topTrailing) {
                if let notchTrailing {
                    Rectangle()
                        .fill(SakugaTheme.card)
                        .frame(width: 11, height: 11)
                        .overlay(alignment: .topLeading) {
                            Path { path in
                                path.move(to: CGPoint(x: 0, y: 11))
                                path.addLine(to: CGPoint(x: 0, y: 0))
                                path.addLine(to: CGPoint(x: 11, y: 0))
                            }
                            .stroke(SakugaTheme.ink, lineWidth: 2)
                        }
                        .rotationEffect(.degrees(45))
                        .offset(x: -notchTrailing, y: -5)
                }
            }
    }
}

struct SakugaMenuHeader: View {
    let text: String

    var body: some View {
        Text(text.uppercased())
            .font(.system(size: 10.5, weight: .black, design: .rounded))
            .tracking(0.5)
            .foregroundStyle(SakugaTheme.dim)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 14)
            .padding(.top, 8)
            .padding(.bottom, 3)
            .accessibilityAddTraits(.isHeader)
    }
}

struct SakugaMenuDivider: View {
    var body: some View {
        Rectangle()
            .fill(SakugaTheme.divider)
            .frame(height: 1)
            .padding(.vertical, 5)
            .padding(.horizontal, 10)
            .accessibilityHidden(true)
    }
}

/// One menu line: hover lights the row and draws an accent bar on the left.
/// A current choice shows «сейчас» and does nothing.
struct SakugaMenuItem: View {
    enum Leading {
        case none
        case dot(Color)
        case icon(String)
    }

    let title: String
    var leading: Leading = .none
    var isCurrent: Bool = false
    var isDestructive: Bool = false
    let action: () -> Void

    @State private var hovering = false

    var body: some View {
        Button {
            guard !isCurrent else { return }
            action()
        } label: {
            HStack(spacing: 9) {
                leadingView
                    .frame(width: 14)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(isCurrent ? SakugaTheme.dim : (isDestructive ? VGTokens.Colors.statusDanger : SakugaTheme.ink))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 6)
                if isCurrent {
                    Text(L("сейчас"))
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(SakugaTheme.dim)
                }
            }
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(hovering && !isCurrent ? SakugaTheme.surface2 : Color.clear)
        .overlay(alignment: .leading) {
            if hovering && !isCurrent {
                UnevenRoundedRectangle(bottomTrailingRadius: 4, topTrailingRadius: 4)
                    .fill(isDestructive ? VGTokens.Colors.statusDanger : SakugaTheme.accent)
                    .frame(width: 4)
                    .padding(.vertical, 3)
            }
        }
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
    }

    @ViewBuilder
    private var leadingView: some View {
        switch leading {
        case .none:
            Color.clear
        case .dot(let color):
            Circle().fill(color).frame(width: 8, height: 8)
        case .icon(let name):
            Image(systemName: name)
                .font(.system(size: 11, weight: .heavy))
                .foregroundStyle(isDestructive ? VGTokens.Colors.statusDanger : SakugaTheme.dim)
        }
    }
}
