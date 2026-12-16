import SwiftUI

/// The global shortcut drawn as keycaps (`⌃ ⌥ ⌘ V`).
struct HotkeyKeycaps: View {
    let display: String
    var isEnabled: Bool = true

    private static let modifierGlyphs: Set<Character> = ["⌃", "⌥", "⇧", "⌘"]

    /// Splits `⌃⌥⌘F12` into `["⌃", "⌥", "⌘", "F12"]`: every leading modifier glyph is a key, the rest is one key.
    static func keys(from display: String) -> [String] {
        var keys: [String] = []
        var rest = Substring(display)
        while let first = rest.first, modifierGlyphs.contains(first) {
            keys.append(String(first))
            rest = rest.dropFirst()
        }
        if !rest.isEmpty { keys.append(String(rest)) }
        return keys
    }

    var body: some View {
        HStack(spacing: 3) {
            ForEach(Array(Self.keys(from: display).enumerated()), id: \.offset) { _, key in
                Text(key)
                    .font(VGTokens.Typography.monoCaption.weight(.bold))
                    .foregroundStyle(SakugaTheme.ink)
                    .frame(minWidth: 18, minHeight: 20)
                    .padding(.horizontal, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(SakugaTheme.softShadow)
                            .offset(x: 1, y: 1.5)
                    )
                    .background(RoundedRectangle(cornerRadius: 5, style: .continuous).fill(SakugaTheme.card))
                    .overlay(RoundedRectangle(cornerRadius: 5, style: .continuous).strokeBorder(SakugaTheme.ink, lineWidth: 1.2))
            }
        }
        .opacity(isEnabled ? 1 : 0.45)
        .accessibilityHidden(true)
    }
}
