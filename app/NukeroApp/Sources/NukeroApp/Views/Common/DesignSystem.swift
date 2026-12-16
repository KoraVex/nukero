import SwiftUI
import AppKit

/// Thread-safe in-memory cache for application icons and bundle existence checks.
public final class AppIconCache: @unchecked Sendable {
    public static let shared = AppIconCache()

    private let iconCache = NSCache<NSString, NSImage>()
    private let lock = NSLock()
    private var existsCache: [String: (exists: Bool, checkedAt: Date)] = [:]
    private let existsTTL: TimeInterval = 10.0
    internal static let maxExistsEntries: Int = 512

    private init() {
        iconCache.countLimit = 256
    }

    internal var cachedExistsCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return existsCache.count
    }

    public func exists(_ path: String) -> Bool {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let now = Date()
        lock.lock()
        if let entry = existsCache[trimmed], now.timeIntervalSince(entry.checkedAt) < existsTTL {
            lock.unlock()
            return entry.exists
        }
        lock.unlock()

        let found = FileManager.default.fileExists(atPath: trimmed)
        lock.lock()
        if existsCache[trimmed] == nil && existsCache.count >= Self.maxExistsEntries {
            existsCache = existsCache.filter { now.timeIntervalSince($0.value.checkedAt) < existsTTL }
            if existsCache.count >= Self.maxExistsEntries {
                existsCache.removeAll(keepingCapacity: true)
            }
        }
        existsCache[trimmed] = (found, now)
        lock.unlock()
        return found
    }

    public func icon(forAppPath path: String) -> NSImage? {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let key = trimmed as NSString
        if let cached = iconCache.object(forKey: key) {
            return cached
        }
        guard exists(trimmed) else { return nil }

        let image = NSWorkspace.shared.icon(forFile: trimmed)
        iconCache.setObject(image, forKey: key)
        return image
    }

    public func iconOrDefault(forAppPath path: String) -> NSImage {
        if let cached = icon(forAppPath: path) {
            return cached
        }
        let key = path as NSString
        if let cached = iconCache.object(forKey: key) {
            return cached
        }
        let image = NSWorkspace.shared.icon(forFile: path)
        iconCache.setObject(image, forKey: key)
        return image
    }
}

// MARK: - Reusable Components

public struct VGCard<Content: View>: View {
    let padding: CGFloat
    let accentBorder: Color?
    let content: Content

    public init(
        padding: CGFloat = VGComponentTokens.Card.padding,
        accentBorder: Color? = nil,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.accentBorder = accentBorder
        self.content = content()
    }

    public var body: some View {
        content
            .padding(padding)
            .sakugaSurface(
                cornerRadius: VGComponentTokens.Card.cornerRadius,
                borderWidth: accentBorder != nil
                    ? VGComponentTokens.Card.accentBorderWidth
                    : VGComponentTokens.Card.borderWidth,
                borderColor: accentBorder ?? VGComponentTokens.Card.border,
                shadowColor: SakugaTheme.softShadow,
                shadowOffset: SakugaTheme.Metrics.compactShadowOffset,
                backgroundColor: VGComponentTokens.Card.background
            )
    }
}

public struct VGPageHeader<Actions: View>: View {
    let title: String
    let subtitle: String?
    let actions: Actions

    public init(
        title: String,
        subtitle: String? = nil,
        @ViewBuilder actions: () -> Actions = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.actions = actions()
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .center, spacing: VGTokens.Spacing.gridGap) {
                VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                    Text(title)
                        .font(VGTokens.Typography.pageTitle)
                        .foregroundStyle(VGTokens.Colors.textPrimary)

                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(VGTokens.Typography.caption)
                            .foregroundStyle(VGTokens.Colors.textSecondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: VGTokens.Spacing.gridGap)

                actions
            }
            .padding(.horizontal, VGTokens.Spacing.pagePadding)
            .padding(.vertical, VGTokens.Spacing.cardPaddingCompact)
            .background(SakugaTheme.card)

            Divider().overlay(SakugaTheme.divider)
                .opacity(0.6)
        }
    }
}

public struct VGSectionHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let trailing: Trailing

    public init(
        _ title: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing = { EmptyView() }
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: VGPrimitives.Space.s2) {
                Text(title)
                    .font(VGTokens.Typography.cardTitle)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(VGTokens.Typography.caption)
                        .foregroundStyle(VGTokens.Colors.textSecondary)
                }
            }
            Spacer()
            trailing
        }
    }
}

public struct VGStatusBadge: View {
    public enum Tone {
        case protected
        case warning
        case danger
        case accent
        case neutral

        var color: Color {
            switch self {
            case .protected: return VGTokens.Colors.statusProtected
            case .warning: return VGTokens.Colors.statusWarning
            case .danger: return VGTokens.Colors.statusDanger
            case .accent: return VGTokens.Colors.accentPrimary
            case .neutral: return VGTokens.Colors.textSecondary
            }
        }
    }

    let text: String
    let tone: Tone
    let showDot: Bool

    public init(_ text: String, tone: Tone = .neutral, showDot: Bool = false) {
        self.text = text
        self.tone = tone
        self.showDot = showDot
    }

    public var body: some View {
        HStack(spacing: VGPrimitives.Space.s4) {
            if showDot {
                Circle()
                    .fill(tone.color)
                    .frame(width: VGComponentTokens.Badge.dotSize, height: VGComponentTokens.Badge.dotSize)
                    .accessibilityHidden(true)
            }
            Text(text)
                .font(VGTokens.Typography.badge)
                .monospacedDigit()
        }
        .padding(.horizontal, VGComponentTokens.Badge.horizontalPadding)
        .padding(.vertical, VGComponentTokens.Badge.verticalPadding)
        .foregroundStyle(tone == .neutral ? VGTokens.Colors.textSecondary : tone.color)
        .background(
            RoundedRectangle(cornerRadius: VGComponentTokens.Badge.cornerRadius, style: .continuous)
                .fill(tone == .neutral ? VGTokens.Colors.surfaceLevel2 : tone.color.opacity(VGComponentTokens.Badge.fillOpacity))
        )
        .overlay(
            RoundedRectangle(cornerRadius: VGComponentTokens.Badge.cornerRadius, style: .continuous)
                .strokeBorder(
                    tone == .neutral ? VGTokens.Colors.borderSubtle : tone.color.opacity(VGComponentTokens.Badge.borderOpacity),
                    lineWidth: 0.5
                )
        )
    }
}

public struct VGKeyValueRow: View {
    let key: String
    let value: String
    let valueColor: Color
    let monospaced: Bool

    public init(
        _ key: String,
        value: String,
        valueColor: Color = VGTokens.Colors.textPrimary,
        monospaced: Bool = true
    ) {
        self.key = key
        self.value = value
        self.valueColor = valueColor
        self.monospaced = monospaced
    }

    public var body: some View {
        HStack(alignment: .top, spacing: VGPrimitives.Space.s10) {
            Text(key)
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
                .fixedSize(horizontal: true, vertical: false)

            Spacer(minLength: VGTokens.Spacing.inlineGap)

            Text(value)
                .font(monospaced ? VGTokens.Typography.monoCaption.weight(.medium) : VGTokens.Typography.captionEmphasis)
                .monospacedDigit()
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
                .lineLimit(2)
        }
    }
}

public struct VGSearchField: View {
    let placeholder: String
    @FocusState private var hasFocus: Bool
    @Binding var text: String

    public init(_ placeholder: String, text: Binding<String>) {
        self.placeholder = placeholder
        self._text = text
    }

    public var body: some View {
        HStack(spacing: VGTokens.Spacing.inlineGap) {
            Image(systemName: "magnifyingglass")
                .font(VGTokens.Typography.caption)
                .foregroundStyle(VGTokens.Colors.textSecondary)
                .accessibilityHidden(true)

            TextField(placeholder, text: $text)
                .focused($hasFocus)
                .textFieldStyle(.plain)
                .font(VGTokens.Typography.body)

            if !text.isEmpty {
                Button {
                    text = ""
                    hasFocus = true
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(VGTokens.Typography.caption)
                }
                .buttonStyle(VGIconButtonStyle())
                .help(L("Очистить поиск"))
                .accessibilityLabel(L("Очистить поиск"))
            }
        }
        .padding(.horizontal, VGPrimitives.Space.s10)
        .frame(height: VGPrimitives.Space.s32)
        .background(
            RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                .fill(SakugaTheme.card)
        )
        .overlay(
            RoundedRectangle(cornerRadius: VGTokens.Radius.control, style: .continuous)
                .strokeBorder(hasFocus ? SakugaTheme.accentText : SakugaTheme.dim, lineWidth: hasFocus ? 2 : 1)
        )
    }
}

public struct VGEmptyStateView: View {
    let icon: String
    let title: String
    let message: String
    let actionTitle: String?
    let action: (() -> Void)?

    public init(
        icon: String,
        title: String,
        message: String,
        actionTitle: String? = nil,
        action: (() -> Void)? = nil
    ) {
        self.icon = icon
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        VStack(spacing: VGTokens.Spacing.gridGap) {
            ZStack {
                RoundedRectangle(cornerRadius: VGTokens.Radius.card, style: .continuous)
                    .fill(VGTokens.Colors.surfaceLevel2)
                    .frame(width: 48, height: 48)
                Image(systemName: icon)
                    .font(VGTokens.Typography.emptyIcon)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
            }
            .accessibilityHidden(true)

            VStack(spacing: VGTokens.Spacing.microGap) {
                Text(title)
                    .font(VGTokens.Typography.cardTitle)
                    .foregroundStyle(VGTokens.Colors.textPrimary)

                Text(message)
                    .font(VGTokens.Typography.caption)
                    .foregroundStyle(VGTokens.Colors.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 380)
            }

            if let actionTitle, let action {
                SakugaButton(actionTitle, variant: .primary, impact: .medium, compact: true, action: action)
                    .padding(.top, VGTokens.Spacing.microGap)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(VGPrimitives.Space.s32)
    }
}

public struct VGLoadingStateView: View {
    let message: String
    let paused: Bool

    public init(_ message: String, paused: Bool = false) {
        self.message = message
        self.paused = paused
    }

    public var body: some View {
        VStack(spacing: VGTokens.Spacing.gridGap) {
            SakugaProgress(label: message, paused: paused)
                .frame(maxWidth: 260)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(VGPrimitives.Space.s32)
    }
}

public struct VGErrorBanner: View {
    public enum Tone {
        case danger
        case warning
    }

    let message: String
    let retryTitle: String?
    let onRetry: (() -> Void)?
    let tone: Tone

    public init(
        message: String,
        retryTitle: String? = nil,
        tone: Tone = .danger,
        onRetry: (() -> Void)? = nil
    ) {
        self.message = message
        self.retryTitle = retryTitle
        self.tone = tone
        self.onRetry = onRetry
    }

    private var toneColor: Color {
        tone == .danger ? VGTokens.Colors.statusDanger : VGTokens.Colors.statusWarning
    }

    public var body: some View {
        VGCard(padding: VGComponentTokens.Card.paddingCompact, accentBorder: toneColor.opacity(0.6)) {
            HStack(spacing: VGPrimitives.Space.s10) {
                Image(systemName: tone == .danger ? "exclamationmark.triangle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(toneColor)
                    .accessibilityHidden(true)
                Text(message)
                    .font(VGTokens.Typography.body)
                    .foregroundStyle(VGTokens.Colors.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: VGTokens.Spacing.inlineGap)
                if let retryTitle, let onRetry {
                    SakugaButton(retryTitle, variant: .secondary, impact: .light, compact: true, action: onRetry)
                }
            }
        }
    }
}

public struct VGCopyButton: View {
    let valueToCopy: String
    let label: String?
    let helpText: String
    let onCopied: (() -> Void)?

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode = false
    @State private var copyID: UUID?
    private var isCopied: Bool { copyID != nil }

    public init(
        _ valueToCopy: String,
        label: String? = nil,
        helpText: String = L("Скопировать"),
        onCopied: (() -> Void)? = nil
    ) {
        self.valueToCopy = valueToCopy
        self.label = label
        self.helpText = helpText
        self.onCopied = onCopied
    }

    public var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(valueToCopy, forType: .string) else { return }
            copyID = UUID()
            onCopied?()
        } label: {
            HStack(spacing: VGPrimitives.Space.s4) {
                Image(systemName: isCopied ? "checkmark" : "doc.on.doc")
                    .font(VGTokens.Typography.captionEmphasis)
                    .foregroundStyle(isCopied ? VGTokens.Colors.statusProtected : VGTokens.Colors.textSecondary)
                    .accessibilityHidden(true)
                if let label {
                    Text(isCopied ? L("Скопировано") : label)
                        .font(VGTokens.Typography.captionEmphasis)
                        .foregroundStyle(isCopied ? VGTokens.Colors.statusProtected : VGTokens.Colors.textPrimary)
                }
            }
            .frame(
                minWidth: label == nil ? VGComponentTokens.Button.minIconHitTarget : nil,
                minHeight: VGComponentTokens.Button.minIconHitTarget
            )
            .padding(.horizontal, label == nil ? 0 : VGPrimitives.Space.s8)
            .background(Capsule().fill(VGTokens.Colors.statusProtected.opacity(isCopied ? 0.13 : 0)))
            .contentTransition(reduceMotion || quietMode ? .identity : .symbolEffect(.replace))
            .animation(reduceMotion || quietMode ? nil : .spring(duration: 0.24), value: isCopied)
        }
        .buttonStyle(VGIconButtonStyle())
        .task(id: copyID) {
            guard copyID != nil else { return }
            do { try await Task.sleep(for: .seconds(1.5)) } catch { return }
            copyID = nil
        }
        .onChange(of: valueToCopy) { copyID = nil }
        .help(helpText)
        .accessibilityLabel(isCopied ? L("Скопировано") : (label ?? helpText))
    }
}

public struct VGUnsavedChangesBar: View {
    let isApplying: Bool
    let onDiscard: () -> Void
    let onApply: () -> Void

    public var body: some View {
        VStack(spacing: 0) {
            Divider().overlay(SakugaTheme.divider)
            HStack(spacing: VGTokens.Spacing.gridGap) {
                HStack(spacing: VGTokens.Spacing.inlineGap) {
                    Circle()
                        .fill(VGTokens.Colors.statusWarning)
                        .frame(width: 7, height: 7)
                        .accessibilityHidden(true)
                    Text(L("Есть несохранённые изменения правил"))
                        .font(VGTokens.Typography.bodyEmphasis)
                        .foregroundStyle(VGTokens.Colors.textPrimary)
                }

                Spacer()

                SakugaButton(L("Сбросить"), variant: .secondary, impact: .light, action: onDiscard)
                    .disabled(isApplying)

                SakugaButton(L("Применить изменения"), systemImage: "checkmark", variant: .primary, impact: .high, isLoading: isApplying, action: onApply)
                    .disabled(isApplying)
            }
            .padding(.horizontal, VGTokens.Spacing.pagePadding)
            .padding(.vertical, VGTokens.Spacing.cardPaddingCompact)
            .background(VGTokens.Colors.statusWarning.opacity(0.08))
        }
    }
}

public struct VGHoverRowModifier: ViewModifier {
    let cornerRadius: CGFloat
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false

    public func body(content: Content) -> some View {
        content
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(isHovered ? VGTokens.Colors.surfaceHover : .clear)
            )
            .onHover { hovering in
                withAnimation(VGTokens.Motion.hover(reduceMotion: reduceMotion)) {
                    isHovered = hovering
                }
            }
    }
}

public extension View {
    func vgHoverRow(cornerRadius: CGFloat = VGComponentTokens.Row.cornerRadius) -> some View {
        modifier(VGHoverRowModifier(cornerRadius: cornerRadius))
    }
}

// MARK: - Focus-Aware Native Button Styles

/// Accessible icon-only button style with 28pt minimum hit target, hover feedback, and visible focus ring.
public struct VGIconButtonStyle: ButtonStyle {
    let isDestructive: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    public init(isDestructive: Bool = false) {
        self.isDestructive = isDestructive
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(foregroundColor(isPressed: configuration.isPressed))
            .frame(
                minWidth: VGComponentTokens.Button.minIconHitTarget,
                minHeight: VGComponentTokens.Button.minIconHitTarget
            )
            .background(
                RoundedRectangle(cornerRadius: VGComponentTokens.Button.cornerRadius, style: .continuous)
                    .fill(backgroundColor(isPressed: configuration.isPressed))
            )
            .contentShape(RoundedRectangle(cornerRadius: VGComponentTokens.Button.cornerRadius, style: .continuous))
            .onHover { hovering in
                withAnimation(VGTokens.Motion.hover(reduceMotion: reduceMotion)) {
                    isHovered = hovering
                }
            }
            .opacity(isEnabled ? 1.0 : 0.45)
    }

    private func foregroundColor(isPressed: Bool) -> Color {
        if isDestructive && (isHovered || isPressed) {
            return VGTokens.Colors.statusDanger
        }
        return (isHovered || isPressed) ? VGTokens.Colors.textPrimary : VGTokens.Colors.textSecondary
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isPressed {
            return VGTokens.Colors.sidebarSelection
        }
        if isHovered {
            return isDestructive ? VGTokens.Colors.statusDanger.opacity(0.12) : VGTokens.Colors.surfaceHover
        }
        return .clear
    }
}

/// Subtle surface button style for secondary/sidebar actions with hover, pressed state, and focus ring.
public struct VGSurfaceButtonStyle: ButtonStyle {
    let isHighlighted: Bool
    let highlightTint: Color

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    public init(isHighlighted: Bool = false, highlightTint: Color = VGTokens.Colors.accentPrimary) {
        self.isHighlighted = isHighlighted
        self.highlightTint = highlightTint
    }

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .background(
                RoundedRectangle(cornerRadius: VGComponentTokens.Button.cornerRadius, style: .continuous)
                    .fill(backgroundColor(isPressed: configuration.isPressed))
            )
            .overlay(
                RoundedRectangle(cornerRadius: VGComponentTokens.Button.cornerRadius, style: .continuous)
                    .strokeBorder(
                        isHighlighted ? highlightTint : SakugaTheme.ink,
                        lineWidth: 1.6
                    )
            )
            .background(
                RoundedRectangle(cornerRadius: VGComponentTokens.Button.cornerRadius, style: .continuous)
                    .fill(SakugaTheme.softShadow)
                    .offset(
                        x: configuration.isPressed ? 1 : 2,
                        y: configuration.isPressed ? 1 : 3
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: VGComponentTokens.Button.cornerRadius, style: .continuous))
            .onHover { hovering in
                withAnimation(VGTokens.Motion.hover(reduceMotion: reduceMotion)) {
                    isHovered = hovering
                }
            }
            .opacity(isEnabled ? 1.0 : 0.5)
    }

    private func backgroundColor(isPressed: Bool) -> Color {
        if isPressed {
            return isHighlighted ? highlightTint.opacity(0.22) : VGTokens.Colors.sidebarSelection
        }
        if isHovered {
            return isHighlighted ? highlightTint.opacity(0.18) : VGTokens.Colors.surfaceHover
        }
        return isHighlighted ? highlightTint.opacity(0.14) : VGTokens.Colors.surfaceLevel1
    }
}

/// Keep the entire heading clickable, including the space before the chevron.
struct SakugaDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode = false

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion || quietMode ? nil : .spring(duration: 0.26, bounce: 0.08)) {
                    configuration.isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    configuration.label
                        .font(VGTokens.Typography.cardTitle)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(VGTokens.Typography.iconSmall)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .foregroundStyle(SakugaTheme.accentText)
                        .accessibilityHidden(true)
                }
                .foregroundStyle(SakugaTheme.ink)
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? L("Развёрнуто") : L("Свёрнуто"))

            if configuration.isExpanded {
                configuration.content.transition(.opacity)
            }
        }
    }
}
