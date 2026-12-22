import SwiftUI

// Form controls after the sakuga-vfx `input`, `select` and `stepper` presets: opaque paper fill,
// an ink outline, a hard lavender offset shadow, accent focus and light (Tier 3) feedback only.

// MARK: - SakugaField

/// A single-line text or secure field in Paper & Ink. The outline turns accent while focused and
/// danger when `isInvalid`; the hard shadow steps in by a point while typing (squash, no particles).
public struct SakugaField: View {
    let placeholder: String
    @Binding var text: String
    var secure: Bool = false
    var isInvalid: Bool = false
    var monospaced: Bool = true

    @FocusState private var focused: Bool

    public init(_ placeholder: String, text: Binding<String>, secure: Bool = false, isInvalid: Bool = false, monospaced: Bool = true) {
        self.placeholder = placeholder
        _text = text
        self.secure = secure
        self.isInvalid = isInvalid
        self.monospaced = monospaced
    }

    private var outline: Color {
        if isInvalid { return VGTokens.Colors.statusDanger }
        return focused ? SakugaTheme.accentText : SakugaTheme.ink
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
        Group {
            if secure {
                SecureField(placeholder, text: $text)
            } else {
                TextField(placeholder, text: $text)
            }
        }
        .textFieldStyle(.plain)
        .font(monospaced ? .system(size: 12.5, weight: .medium, design: .monospaced) : .system(size: 13, weight: .medium))
        .foregroundStyle(SakugaTheme.ink)
        .autocorrectionDisabled()
        .focused($focused)
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(shape.fill(SakugaTheme.card))
        .overlay(shape.strokeBorder(outline, lineWidth: focused || isInvalid ? SakugaTheme.Metrics.boldBorderWidth : SakugaTheme.Metrics.borderWidth))
        .background(
            shape.fill(SakugaTheme.softShadow)
                .offset(focused ? CGSize(width: 1, height: 2) : SakugaTheme.Metrics.compactShadowOffset)
        )
        .animation(.spring(response: 0.22, dampingFraction: 0.7), value: focused)
        .accessibilityLabel(placeholder)
    }
}

// MARK: - SakugaDropdown

/// A select: an ink-outlined capsule with a chevron that opens a Paper & Ink list (ink dividers,
/// the chosen row on lavender with an accent check). Replaces pop-up `Picker`s.
public struct SakugaDropdown<ID: Hashable>: View {
    public struct Option: Identifiable {
        public let id: ID
        public let title: String
        public init(id: ID, title: String) {
            self.id = id
            self.title = title
        }
    }

    let options: [Option]
    @Binding var selection: ID
    let label: String
    var width: CGFloat?

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @State private var open = false
    @State private var rectBox = StageFrameBox()
    @State private var hovering = false
    @State private var closedAt: Date = .distantPast

    public init(options: [Option], selection: Binding<ID>, label: String, width: CGFloat? = nil) {
        self.options = options
        _selection = selection
        self.label = label
        self.width = width
    }

    private var currentTitle: String {
        options.first { $0.id == selection }?.title ?? ""
    }

    public var body: some View {
        Button {
            guard SakugaPopoverToggle.mayOpen(open: open, closedAt: closedAt) else { return }
            open.toggle()
            if open, !(quietMode || reduceMotion) { fx?.triggerSecondaryClick(rect: rectBox.rect) }
        } label: {
            HStack(spacing: 10) {
                Text(currentTitle)
                    .font(.system(size: 13, weight: .heavy, design: .rounded))
                    .foregroundStyle(SakugaTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .black))
                    .foregroundStyle(SakugaTheme.ink)
                    .rotationEffect(.degrees(open ? 180 : 0))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(width: width, height: 30)
            .background(Capsule().fill(hovering ? SakugaTheme.surface2 : SakugaTheme.card))
            .overlay(Capsule().strokeBorder(open ? SakugaTheme.accentText : SakugaTheme.ink, lineWidth: SakugaTheme.Metrics.borderWidth))
            .background(
                Capsule().fill(SakugaTheme.softShadow)
                    .offset(open ? CGSize(width: 1, height: 2) : SakugaTheme.Metrics.compactShadowOffset)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .onChange(of: open) { _, isOpen in if !isOpen { closedAt = Date() } }
        .sakugaStageFrame(rectBox)
        .animation(.spring(response: 0.2, dampingFraction: 0.6), value: open)
        .accessibilityLabel(label)
        .accessibilityValue(currentTitle)
        .sakugaPopover(isPresented: $open, arrowEdge: .bottom) {
            list
        }
    }

    private var list: some View {
        VStack(spacing: 0) {
            ForEach(Array(options.enumerated()), id: \.element.id) { index, option in
                if index > 0 {
                    Rectangle().fill(SakugaTheme.ink.opacity(0.85)).frame(height: 1.5).accessibilityHidden(true)
                }
                SakugaDropdownRow(title: option.title, isSelected: option.id == selection) {
                    selection = option.id
                    open = false
                    if !(quietMode || reduceMotion) {
                        fx?.ticks(x: rectBox.rect.maxX - 18, y: rectBox.rect.midY, n: 3, r: 12, len: 7)
                    }
                }
            }
        }
        .frame(minWidth: max(180, width ?? 0))
        .fixedSize(horizontal: true, vertical: true)
        .padding(6)
    }
}

private struct SakugaDropdownRow: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Text(title)
                    .font(.system(size: 13, weight: .bold, design: .rounded))
                    .foregroundStyle(SakugaTheme.ink)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: "checkmark")
                    .font(.system(size: 12, weight: .black))
                    .foregroundStyle(SakugaTheme.accentText)
                    .opacity(isSelected ? 1 : 0)
                    .scaleEffect(isSelected ? 1 : 0.4)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 12)
            .frame(height: 32)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? SakugaTheme.softShadow.opacity(0.55) : (hovering ? SakugaTheme.surface2 : Color.clear))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - SakugaStepper

/// A number in an ink pill between − and + caps. The caps squash on press; the end of the range disables them.
public struct SakugaStepper: View {
    @Binding var value: Int
    let range: ClosedRange<Int>
    let label: String
    let format: (Int) -> String

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @State private var rectBox = StageFrameBox()
    @State private var bump: CGFloat = 0

    public init(value: Binding<Int>, in range: ClosedRange<Int>, label: String, format: @escaping (Int) -> String = { "\($0)" }) {
        _value = value
        self.range = range
        self.label = label
        self.format = format
    }

    public var body: some View {
        HStack(spacing: 2) {
            cap("minus", enabled: value > range.lowerBound, delta: -1)
            Text(format(value))
                .font(.system(size: 13, weight: .black, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(SakugaTheme.ink)
                .frame(minWidth: 44)
                .offset(y: bump)
            cap("plus", enabled: value < range.upperBound, delta: 1)
        }
        .padding(.horizontal, 3)
        .frame(height: 30)
        .background(Capsule().fill(SakugaTheme.card))
        .overlay(Capsule().strokeBorder(SakugaTheme.ink, lineWidth: SakugaTheme.Metrics.borderWidth))
        .background(Capsule().fill(SakugaTheme.softShadow).offset(SakugaTheme.Metrics.compactShadowOffset))
        .sakugaStageFrame(rectBox)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(format(value))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: step(1)
            case .decrement: step(-1)
            @unknown default: break
            }
        }
    }

    private func cap(_ symbol: String, enabled: Bool, delta: Int) -> some View {
        Button { step(delta) } label: {
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .black))
                .foregroundStyle(SakugaTheme.ink)
                .frame(width: 24, height: 24)
                .background(Circle().fill(SakugaTheme.surface2))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
    }

    private func step(_ delta: Int) {
        let next = min(range.upperBound, max(range.lowerBound, value + delta))
        guard next != value else { return }
        value = next
        guard !(quietMode || reduceMotion) else { return }
        bump = delta > 0 ? -3 : 3
        withAnimation(.spring(response: 0.25, dampingFraction: 0.45)) { bump = 0 }
        fx?.ticks(x: delta > 0 ? rectBox.rect.maxX - 12 : rectBox.rect.minX + 12, y: rectBox.rect.minY + 4, n: 2, r: 10, len: 6)
    }
}
