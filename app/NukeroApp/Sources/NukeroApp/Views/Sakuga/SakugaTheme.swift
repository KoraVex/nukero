import SwiftUI
import AppKit

/// Sakuga VFX visual system: "Paper & Ink" (Light) and "Midnight Ink" (Dark).
/// Sharp 1.5–2.5 pt ink outlines, zero-blur offset comic shadows, flat two-tone fills,
/// and pink-crimson impact accents.
public enum SakugaTheme {
    private static func adaptive(
        dark: NSColor,
        light: NSColor,
        highContrastDark: NSColor? = nil,
        highContrastLight: NSColor? = nil
    ) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let match = appearance.bestMatch(from: [
                .darkAqua,
                .aqua,
                .accessibilityHighContrastDarkAqua,
                .accessibilityHighContrastAqua
            ])
            switch match {
            case .accessibilityHighContrastDarkAqua:
                return highContrastDark ?? dark
            case .accessibilityHighContrastAqua:
                return highContrastLight ?? light
            case .darkAqua:
                return dark
            default:
                return light
            }
        })
    }

    public enum Palette {
        // Light ("Paper")
        static let paperBgLight = NSColor(srgbRed: 0.973, green: 0.969, blue: 0.992, alpha: 1.0) // #F8F7FD
        static let cardLight = NSColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)         // #FFFFFF
        static let surface2Light = NSColor(srgbRed: 0.945, green: 0.937, blue: 0.988, alpha: 1.0) // #F1EFFC
        static let inkLight = NSColor(srgbRed: 0.114, green: 0.102, blue: 0.290, alpha: 1.0)      // #1D1A4A
        static let dimLight = NSColor(srgbRed: 0.357, green: 0.337, blue: 0.522, alpha: 1.0)      // #5B5685 (>= 4.5:1 on Paper/Card)
        static let dimLightHighContrast = NSColor(srgbRed: 0.231, green: 0.216, blue: 0.388, alpha: 1.0) // #3B3763
        static let softLight = NSColor(srgbRed: 0.722, green: 0.702, blue: 1.0, alpha: 1.0)       // #B8B3FF
        static let priLight = NSColor(srgbRed: 0.561, green: 0.553, blue: 0.969, alpha: 1.0)      // #8F8DF7
        static let lineLight = NSColor(srgbRed: 0.353, green: 0.310, blue: 0.847, alpha: 1.0)     // #5A4FD8
        static let trackLight = NSColor(srgbRed: 0.788, green: 0.796, blue: 0.878, alpha: 1.0)    // #C9CBE0

        // Dark ("Midnight Ink")
        static let paperBgDark = NSColor(srgbRed: 0.075, green: 0.067, blue: 0.165, alpha: 1.0)   // #13112A
        static let cardDark = NSColor(srgbRed: 0.114, green: 0.102, blue: 0.235, alpha: 1.0)      // #1D1A3C
        static let surface2Dark = NSColor(srgbRed: 0.153, green: 0.137, blue: 0.302, alpha: 1.0)  // #27234D
        static let inkDark = NSColor(srgbRed: 0.949, green: 0.941, blue: 1.0, alpha: 1.0)         // #F2F0FF
        static let dimDark = NSColor(srgbRed: 0.737, green: 0.718, blue: 0.910, alpha: 1.0)       // #BCB7E8 (8.8:1 on Card; #A8A2D8 read as soft)
        static let dimDarkHighContrast = NSColor(srgbRed: 0.784, green: 0.765, blue: 0.941, alpha: 1.0) // #C8C3F0
        static let softDark = NSColor(srgbRed: 0.290, green: 0.251, blue: 0.620, alpha: 1.0)      // #4A409E
        static let priDark = NSColor(srgbRed: 0.490, green: 0.478, blue: 0.949, alpha: 1.0)       // #7D7AF2
        static let lineDark = NSColor(srgbRed: 0.604, green: 0.573, blue: 1.0, alpha: 1.0)        // #9A92FF
        static let trackDark = NSColor(srgbRed: 0.212, green: 0.196, blue: 0.408, alpha: 1.0)     // #363268

        // Shared Accent
        static let accentPink = NSColor(srgbRed: 1.0, green: 0.373, blue: 0.659, alpha: 1.0)      // #FF5FA8
        static let accentPinkFill = NSColor(srgbRed: 0.812, green: 0.149, blue: 0.455, alpha: 1.0) // #CF2674 (WCAG AA >= 4.5:1 on Paper & Card)
    }

    public static let background = adaptive(dark: Palette.paperBgDark, light: Palette.paperBgLight)
    public static let card = adaptive(dark: Palette.cardDark, light: Palette.cardLight)
    public static let surface2 = adaptive(dark: Palette.surface2Dark, light: Palette.surface2Light)
    public static let ink = adaptive(dark: Palette.inkDark, light: Palette.inkLight)
    public static let dim = adaptive(
        dark: Palette.dimDark,
        light: Palette.dimLight,
        highContrastDark: Palette.dimDarkHighContrast,
        highContrastLight: Palette.dimLightHighContrast
    )
    public static let divider = adaptive(
        dark: Palette.inkDark.withAlphaComponent(0.30),
        light: Palette.inkLight.withAlphaComponent(0.22),
        highContrastDark: Palette.inkDark.withAlphaComponent(0.55),
        highContrastLight: Palette.inkLight.withAlphaComponent(0.55)
    )
    public static let softShadow = adaptive(dark: Palette.softDark, light: Palette.softLight)
    public static let primary = adaptive(dark: Palette.priDark, light: Palette.priLight)
    public static let effectLine = adaptive(dark: Palette.lineDark, light: Palette.lineLight)
    public static let track = adaptive(dark: Palette.trackDark, light: Palette.trackLight)
    public static let accent = Color(nsColor: Palette.accentPink)
    public static let accentFill = Color(nsColor: Palette.accentPinkFill)
    /// WCAG AA safe accent for text & icons on Paper/Card (#D82E7E in Light, #FF5FA8 in Dark).
    public static let accentText = adaptive(dark: Palette.accentPink, light: Palette.accentPinkFill)

    /// Canvas drawing palette (resolved per appearance or canonical Sakuga light/dark).
    public struct CanvasPalette {
        public let fill: Color
        public let shade: Color
        public let line: Color
        public let accent: Color
        public let ink: Color
        public let sfxFill: Color
        public let sfxEdge: Color

        public static func resolved(for colorScheme: ColorScheme) -> CanvasPalette {
            if colorScheme == .dark {
                return CanvasPalette(
                    fill: Color(nsColor: Palette.cardDark),
                    shade: Color(nsColor: Palette.softDark),
                    line: Color(nsColor: Palette.lineDark),
                    accent: Color(nsColor: Palette.accentPink),
                    ink: Color(nsColor: Palette.inkDark),
                    sfxFill: Color(nsColor: Palette.inkDark),
                    sfxEdge: Color(nsColor: Palette.cardDark)
                )
            }
            return CanvasPalette(
                fill: .white,
                shade: Color(nsColor: Palette.softLight),
                line: Color(nsColor: Palette.lineLight),
                accent: Color(nsColor: Palette.accentPink),
                ink: Color(nsColor: Palette.inkLight),
                sfxFill: Color(nsColor: Palette.inkLight),
                sfxEdge: .white
            )
        }
    }

    public enum Metrics {
        public static let borderWidth: CGFloat = 2.0
        public static let boldBorderWidth: CGFloat = 2.6
        public static let cardRadius: CGFloat = 14
        public static let controlRadius: CGFloat = 11
        public static let shadowOffset = CGSize(width: 3, height: 4)
        public static let compactShadowOffset = CGSize(width: 2, height: 3)
    }
}

/// Hard comic-style shadow + crisp ink outline card modifier (zero blur).
public struct SakugaCardModifier: ViewModifier {
    var cornerRadius: CGFloat = SakugaTheme.Metrics.cardRadius
    var borderWidth: CGFloat = SakugaTheme.Metrics.borderWidth
    var borderColor: Color = SakugaTheme.ink
    var shadowColor: Color = SakugaTheme.softShadow
    var shadowOffset: CGSize = SakugaTheme.Metrics.shadowOffset
    var backgroundColor: Color = SakugaTheme.card

    public func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: borderWidth)
            )
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(shadowColor)
                    .offset(x: shadowOffset.width, y: shadowOffset.height)
            )
    }
}

public extension View {
    func sakugaSurface(
        cornerRadius: CGFloat = SakugaTheme.Metrics.cardRadius,
        borderWidth: CGFloat = SakugaTheme.Metrics.borderWidth,
        borderColor: Color = SakugaTheme.ink,
        shadowColor: Color = SakugaTheme.softShadow,
        shadowOffset: CGSize = SakugaTheme.Metrics.shadowOffset,
        backgroundColor: Color = SakugaTheme.card
    ) -> some View {
        modifier(SakugaCardModifier(
            cornerRadius: cornerRadius,
            borderWidth: borderWidth,
            borderColor: borderColor,
            shadowColor: shadowColor,
            shadowOffset: shadowOffset,
            backgroundColor: backgroundColor
        ))
    }
}
