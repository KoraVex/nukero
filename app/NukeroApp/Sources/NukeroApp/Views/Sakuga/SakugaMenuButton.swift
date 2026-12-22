import SwiftUI
import AppKit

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
    @State private var rectBox = StageFrameBox()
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
            if open, !(quietMode || reduceMotion) { fx?.triggerSecondaryClick(rect: rectBox.rect) }
        } label: {
            label.contentShape(Rectangle())
        }
        .onChange(of: open) { _, isOpen in if !isOpen { closedAt = Date() } }
        .buttonStyle(.plain)
        .sakugaStageFrame(rectBox)
        .sakugaPopover(isPresented: $open, arrowEdge: .bottom) {
            SakugaMenuPanel(minWidth: minWidth, dismiss: { open = false }) { content }
        }
    }
}

/// The body of a Sakuga menu: menu content restyled into Sakuga rows.
struct SakugaMenuPanel<Content: View>: View {
    let minWidth: CGFloat
    let dismiss: () -> Void
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content
        }
        .buttonStyle(SakugaMenuRowStyle(dismiss: dismiss))
        .toggleStyle(SakugaMenuToggleStyle())
        .labelStyle(SakugaMenuLabelStyle())
        .font(.system(size: 13.5, weight: .semibold))
        .padding(.vertical, 6)
        .frame(minWidth: minWidth, alignment: .leading)
        .fixedSize()
    }
}

// MARK: - Right-click menu

public extension View {
    /// A right-click (or Control-click) menu in Sakuga style, opened at the pointer: the same rows as
    /// `SakugaMenuButton`. Replaces SwiftUI `.contextMenu`, whose native `NSMenu` ignores the Sakuga
    /// styles (a check hidden by opacity shows on every row there).
    func sakugaContextMenu<MenuContent: View>(minWidth: CGFloat = 230, @ViewBuilder menu: @escaping () -> MenuContent) -> some View {
        modifier(SakugaContextMenuModifier(minWidth: minWidth, menu: menu))
    }
}

private struct SakugaContextMenuModifier<MenuContent: View>: ViewModifier {
    let minWidth: CGFloat
    let menu: () -> MenuContent

    @State private var open = false
    @State private var anchor = UnitPoint.center

    func body(content: Content) -> some View {
        content
            .overlay {
                GeometryReader { geo in
                    SakugaRightClickCatcher { point in
                        let w = max(geo.size.width, 1), h = max(geo.size.height, 1)
                        anchor = UnitPoint(x: min(max(point.x / w, 0), 1), y: min(max(point.y / h, 0), 1))
                        open = true
                    }
                }
            }
            .sakugaPopover(isPresented: $open, attachmentAnchor: .point(anchor), arrowEdge: .bottom) {
                SakugaMenuPanel(minWidth: minWidth, dismiss: { open = false }) { menu() }
            }
    }
}

/// Transparent AppKit view that takes only right clicks and Control-clicks; every other event
/// (left clicks, scrolling, hover) passes through to the SwiftUI content below it.
private struct SakugaRightClickCatcher: NSViewRepresentable {
    let onRightClick: (CGPoint) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        view.onRightClick = onRightClick
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.onRightClick = onRightClick
    }

    final class CatcherView: NSView {
        var onRightClick: ((CGPoint) -> Void)?

        override var isFlipped: Bool { true }

        static func isMenuClick(_ event: NSEvent?) -> Bool {
            guard let event else { return false }
            switch event.type {
            case .rightMouseDown: return true
            case .leftMouseDown: return event.modifierFlags.contains(.control)
            default: return false
            }
        }

        override func hitTest(_ point: NSPoint) -> NSView? {
            Self.isMenuClick(NSApp.currentEvent) ? super.hitTest(point) : nil
        }

        override func rightMouseDown(with event: NSEvent) {
            onRightClick?(convert(event.locationInWindow, from: nil))
        }

        override func mouseDown(with event: NSEvent) {
            if event.modifierFlags.contains(.control) {
                onRightClick?(convert(event.locationInWindow, from: nil))
            } else {
                super.mouseDown(with: event)
            }
        }

        override func menu(for event: NSEvent) -> NSMenu? { nil }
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
