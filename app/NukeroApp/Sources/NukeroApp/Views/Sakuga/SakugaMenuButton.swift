import SwiftUI

/// A «⋯»-style menu in Paper & Ink: the trigger opens a `sakugaPopover`, and ordinary menu content
/// (`Button`, `Label`, `Toggle`, `Divider`, `Section`) is restyled into Sakuga menu rows — hover light,
/// accent bar, danger tint for `role: .destructive`, a check for toggles. A row closes the menu before
/// its action runs (so an action may open a sheet); a toggle keeps the menu open. Replaces SwiftUI `Menu`.
public struct SakugaMenuButton<Label: View, Content: View>: View {
    private let label: Label
    private let content: Content
    private let minWidth: CGFloat

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @State private var open = false
    @State private var rect: CGRect = .zero
    @State private var closedAt: Date = .distantPast

    public init(minWidth: CGFloat = 230, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.minWidth = minWidth
        self.content = content()
        self.label = label()
    }

    public var body: some View {
        Button {
            // A click on the trigger first closes the open popover (outside click), then lands here:
            // reopening it right away would make the trigger unable to close its own menu.
            guard SakugaPopoverToggle.mayOpen(open: open, closedAt: closedAt) else { return }
            open.toggle()
            if open, !(quietMode || reduceMotion) { fx?.triggerSecondaryClick(rect: rect) }
        } label: {
            label.contentShape(Rectangle())
        }
        .onChange(of: open) { _, isOpen in if !isOpen { closedAt = Date() } }
        .buttonStyle(.plain)
        .sakugaStageFrame($rect)
        .sakugaPopover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 0) {
                content
            }
            .buttonStyle(SakugaMenuRowStyle(dismiss: { open = false }))
            .toggleStyle(SakugaMenuToggleStyle())
            .labelStyle(SakugaMenuLabelStyle())
            .font(.system(size: 13.5, weight: .semibold))
            .padding(.vertical, 6)
            .frame(minWidth: minWidth, alignment: .leading)
            .fixedSize()
        }
    }
}

/// The «⋯» trigger used on cards: a dim ellipsis in a thin rounded frame.
public struct SakugaEllipsisLabel: View {
    var framed: Bool = true
    public init(framed: Bool = true) { self.framed = framed }

    public var body: some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 13, weight: .heavy))
            .foregroundStyle(SakugaTheme.dim)
            .frame(width: 30, height: 30)
            .overlay {
                if framed {
                    RoundedRectangle(cornerRadius: 9).strokeBorder(SakugaTheme.divider, lineWidth: 1.5)
                }
            }
    }
}

/// A checkmark-or-blank icon for single-choice rows, so titles stay aligned.
public struct SakugaMenuCheck: View {
    let isOn: Bool
    public init(_ isOn: Bool) { self.isOn = isOn }
    public var body: some View {
        Image(systemName: "checkmark").opacity(isOn ? 1 : 0)
    }
}

/// A plain line of information inside a menu (not a control).
public struct SakugaMenuNote: View {
    let text: String
    public init(_ text: String) { self.text = text }
    public var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(SakugaTheme.dim)
            .lineLimit(2)
            .truncationMode(.middle)
            .padding(.horizontal, 14)
            .padding(.vertical, 5)
            .frame(maxWidth: 320, alignment: .leading)
    }
}

// MARK: - Row styles

struct SakugaMenuRowStyle: PrimitiveButtonStyle {
    let dismiss: () -> Void

    func makeBody(configuration: Configuration) -> some View {
        SakugaMenuRow(configuration: configuration, dismiss: dismiss)
    }
}

private struct SakugaMenuRow: View {
    let configuration: PrimitiveButtonStyleConfiguration
    let dismiss: () -> Void
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    private var destructive: Bool { configuration.role == .destructive }

    var body: some View {
        Button {
            dismiss()
            configuration.trigger()
        } label: {
            HStack(spacing: 9) {
                configuration.label
                Spacer(minLength: 6)
            }
            .foregroundStyle(destructive ? VGTokens.Colors.statusDanger : SakugaTheme.ink)
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .background(hovering && isEnabled ? SakugaTheme.surface2 : Color.clear)
        .overlay(alignment: .leading) {
            if hovering && isEnabled {
                UnevenRoundedRectangle(bottomTrailingRadius: 4, topTrailingRadius: 4)
                    .fill(destructive ? VGTokens.Colors.statusDanger : SakugaTheme.accent)
                    .frame(width: 4)
                    .padding(.vertical, 3)
            }
        }
        .onHover { hovering = $0 }
    }
}

struct SakugaMenuToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        SakugaMenuToggleRow(configuration: configuration)
    }
}

private struct SakugaMenuToggleRow: View {
    let configuration: ToggleStyleConfiguration
    @Environment(\.isEnabled) private var isEnabled
    @State private var hovering = false

    var body: some View {
        Button {
            configuration.isOn.toggle()
        } label: {
            HStack(spacing: 9) {
                Image(systemName: "checkmark")
                    .font(.system(size: 11, weight: .heavy))
                    .foregroundStyle(SakugaTheme.accentText)
                    .opacity(configuration.isOn ? 1 : 0)
                    .frame(width: 14)
                    .accessibilityHidden(true)
                configuration.label
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(SakugaTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 6)
            }
            .padding(.leading, 14)
            .padding(.trailing, 12)
            .frame(minHeight: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1 : 0.4)
        .background(hovering && isEnabled ? SakugaTheme.surface2 : Color.clear)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(configuration.isOn ? .isSelected : [])
    }
}

struct SakugaMenuLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 9) {
            configuration.icon
                .font(.system(size: 11, weight: .heavy))
                .frame(width: 14)
                .opacity(0.85)
                .accessibilityHidden(true)
            configuration.title
                .font(.system(size: 13.5, weight: .semibold))
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }
}
