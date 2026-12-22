import SwiftUI
import AppKit

// MARK: - 1. SakugaButton

public enum SakugaButtonVariant {
    case primary
    case secondary
    case protected
    case danger
}

public enum SakugaImpactTier {
    case high
    case medium
    case light
}

public struct SakugaButton: View {
    let title: String
    let systemImage: String?
    let variant: SakugaButtonVariant
    let impact: SakugaImpactTier
    let fullWidth: Bool
    let compact: Bool
    let iconOnly: Bool
    let isLoading: Bool
    /// The action opens or closes a sheet, or opens a file panel. AppKit slides those in on the main thread and blocks
    /// it for ~170 ms, which would freeze any effect started on the same click; so such a button plays
    /// only a light squash and runs the action a beat later.
    let opensSheet: Bool
    let action: () -> Void

    @Environment(\.sakugaFX) private var fx
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    @State private var stageRect = StageFrameBox()
    @State private var isInverted: Bool = false
    @State private var tiltDeg: Double = 0
    @State private var scaleX: CGFloat = 1
    @State private var scaleY: CGFloat = 1
    @State private var isPressed: Bool = false

    public init(
        _ title: String,
        systemImage: String? = nil,
        variant: SakugaButtonVariant = .primary,
        impact: SakugaImpactTier? = nil,
        fullWidth: Bool = false,
        compact: Bool = false,
        iconOnly: Bool = false,
        isLoading: Bool = false,
        opensSheet: Bool = false,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.systemImage = systemImage
        self.variant = variant
        self.impact = impact ?? (variant == .primary || variant == .protected ? .high : .medium)
        self.fullWidth = fullWidth
        self.compact = compact
        self.iconOnly = iconOnly
        self.isLoading = isLoading
        self.opensSheet = opensSheet
        self.action = action
    }

    private var isCalm: Bool { quietMode || reduceMotion }

    private var fillColor: Color {
        if isInverted { return variant == .primary ? SakugaTheme.card : SakugaTheme.ink }
        switch variant {
        case .primary: return SakugaTheme.ink
        case .secondary: return SakugaTheme.surface2
        case .protected: return VGTokens.Colors.statusProtectedFill
        case .danger: return VGTokens.Colors.statusDanger
        }
    }

    private var labelColor: Color {
        if isInverted { return variant == .primary ? SakugaTheme.ink : SakugaTheme.card }
        switch variant {
        case .primary: return SakugaTheme.card
        case .secondary: return SakugaTheme.ink
        case .protected, .danger: return VGTokens.Colors.textOnAccent
        }
    }

    private var borderColor: Color {
        switch variant {
        case .primary, .secondary: return SakugaTheme.ink
        case .protected: return SakugaTheme.ink
        case .danger: return SakugaTheme.ink
        }
    }

    public var body: some View {
        Button {
            fireAction()
        } label: {
            HStack(spacing: compact ? 5 : 7) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .tint(labelColor)
                } else if let systemImage {
                    Image(systemName: systemImage)
                        .font(compact ? VGTokens.Typography.buttonIconCompact : VGTokens.Typography.buttonIcon)
                        .accessibilityHidden(true)
                }
                if !iconOnly && !title.isEmpty {
                    Text(title)
                        .font(compact ? VGTokens.Typography.buttonLabelCompact : VGTokens.Typography.buttonLabel)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.85)
                }
            }
            .foregroundStyle(labelColor)
            .padding(.horizontal, iconOnly ? (compact ? 9 : 11) : (compact ? 11 : 16))
            .padding(.vertical, compact ? 6 : 9)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(
                RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                    .fill(fillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: SakugaTheme.Metrics.borderWidth)
            )
            .background(
                RoundedRectangle(cornerRadius: SakugaTheme.Metrics.controlRadius, style: .continuous)
                    .fill(isInverted ? Color.clear : SakugaTheme.softShadow)
                    .offset(
                        x: isPressed ? 1 : SakugaTheme.Metrics.compactShadowOffset.width,
                        y: isPressed ? 1.5 : SakugaTheme.Metrics.compactShadowOffset.height
                    )
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .scaleEffect(x: scaleX, y: scaleY)
        .rotationEffect(.degrees(tiltDeg))
        .opacity(isEnabled ? 1.0 : 0.48)
        .sakugaStageFrame(stageRect)
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard isEnabled, !isPressed else { return }
                    isPressed = true
                    if !isCalm {
                        withAnimation(.spring(response: 0.14, dampingFraction: 0.55)) {
                            scaleX = variant == .primary ? 1.04 : 1.02
                            scaleY = variant == .primary ? 0.9 : 0.94
                        }
                        if impact == .high && !opensSheet {
                            fx?.triggerButtonPress(rect: stageRect.rect)
                        }
                    }
                }
                .onEnded { _ in
                    isPressed = false
                    if !isCalm {
                        withAnimation(.spring(response: 0.24, dampingFraction: 0.48)) {
                            scaleX = 1.0
                            scaleY = 1.0
                        }
                    }
                }
        )
    }

    private func fireAction() {
        guard isEnabled, !isLoading else { return }
        if opensSheet {
            guard !isCalm else { action(); return }
            withAnimation(.spring(response: 0.16, dampingFraction: 0.6)) {
                scaleX = 1.03
                scaleY = 0.93
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                withAnimation(.spring(response: 0.22, dampingFraction: 0.62)) {
                    scaleX = 1.0
                    scaleY = 1.0
                }
                action()
            }
            return
        }
        if !isCalm {
            switch impact {
            case .high:
                isInverted = true
                tiltDeg = -1.5
                scaleX = 1.06
                scaleY = 0.94
                fx?.triggerHighImpact(rect: stageRect.rect, word: .don)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 140_000_000)
                    isInverted = false
                    withAnimation(.spring(response: 0.26, dampingFraction: 0.44)) {
                        tiltDeg = 0
                        scaleX = 0.98
                        scaleY = 1.04
                    }
                    try? await Task.sleep(nanoseconds: 110_000_000)
                    withAnimation(.spring(response: 0.28, dampingFraction: 0.52)) {
                        scaleX = 1.0
                        scaleY = 1.0
                    }
                }
            case .medium:
                withAnimation(.spring(response: 0.22, dampingFraction: 0.48)) {
                    scaleX = 1.035
                    scaleY = 0.96
                }
                fx?.triggerSecondaryClick(rect: stageRect.rect)
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 90_000_000)
                    withAnimation(.spring(response: 0.25, dampingFraction: 0.55)) {
                        scaleX = 1.0
                        scaleY = 1.0
                    }
                }
            case .light:
                withAnimation(.spring(response: 0.18, dampingFraction: 0.6)) {
                    scaleX = 1.02
                    scaleY = 0.94
                }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    withAnimation(.spring(response: 0.2, dampingFraction: 0.65)) {
                        scaleX = 1.0
                        scaleY = 1.0
                    }
                }
            }
        }
        action()
    }
}

// MARK: - 2. SakugaToggle (43-Frame Painted Liquid Switch)

public struct SakugaToggle: View {
    @Binding var isOn: Bool
    var label: String
    var fireImpactBurst: Bool
    var scale: CGFloat

    private let spriteCache = SakugaToggleSpriteCache.shared
    @Environment(\.sakugaFX) private var fx
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    @State private var stageRect = StageFrameBox()
    @State private var sequence: [Int] = [0]
    @State private var seqPos: Int = 0
    @State private var isPlaying: Bool = false
    @State private var lastSyncOn: Bool?

    public init(
        isOn: Binding<Bool>,
        label: String = L("Переключатель"),
        fireImpactBurst: Bool = true,
        scale: CGFloat = 1.0
    ) {
        _isOn = isOn
        self.label = label
        self.fireImpactBurst = fireImpactBurst
        self.scale = scale
    }

    private var isCalm: Bool { quietMode || reduceMotion }

    private var currentFrameIndex: Int {
        guard !sequence.isEmpty else { return isOn ? SakugaToggleSprites.frameCount - 1 : 0 }
        return sequence[min(sequence.count - 1, max(0, seqPos))]
    }

    public var body: some View {
        let hitW: CGFloat = 76 * scale
        let hitH: CGFloat = 38 * scale
        let spriteW: CGFloat = 106 * scale
        let spriteH: CGFloat = 115 * scale

        Button {
            guard isEnabled else { return }
            let next = !isOn
            isOn = next
            playTransition(to: next, fromUser: true)
        } label: {
            ZStack {
                if let cgImage = spriteFrame(at: currentFrameIndex) {
                    Image(decorative: cgImage, scale: 2.0)
                        .resizable()
                        .interpolation(.high)
                        .frame(width: spriteW, height: spriteH)
                        .offset(y: -22 * scale)
                        .allowsHitTesting(false)
                } else {
                    // Crisp Sakuga vector fallback while background sprite decode runs or if unavailable
                    ZStack(alignment: isOn ? .trailing : .leading) {
                        Capsule()
                            .fill(isOn ? SakugaTheme.accent : SakugaTheme.track)
                            .frame(width: hitW, height: hitH)
                            .overlay(Capsule().strokeBorder(SakugaTheme.ink, lineWidth: 2))
                            .background(
                                Capsule()
                                    .fill(SakugaTheme.softShadow)
                                    .offset(x: 2, y: 2.5)
                            )

                        Circle()
                            .fill(SakugaTheme.card)
                            .frame(width: hitH - 8, height: hitH - 8)
                            .overlay(Circle().strokeBorder(SakugaTheme.ink, lineWidth: 2))
                            .padding(4)
                    }
                    .animation(.spring(response: 0.25, dampingFraction: 0.65), value: isOn)
                }
            }
            .frame(width: hitW, height: hitH)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.5)
        .sakugaStageFrame(stageRect)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? L("Включено") : L("Отключено"))
        .onAppear {
            spriteCache.ensureLoaded()
            lastSyncOn = isOn
            sequence = [isOn ? SakugaToggleSprites.frameCount - 1 : 0]
            seqPos = 0
            isPlaying = false
        }
        .onChange(of: isOn) { _, newValue in
            if lastSyncOn != newValue {
                playTransition(to: newValue, fromUser: false)
            }
        }
        .onChange(of: isEnabled) { _, nowEnabled in
            // Re-sync if an async toggle failed/rolled back and isOn stayed at its previous value
            if nowEnabled, lastSyncOn != isOn {
                playTransition(to: isOn, fromUser: false)
            }
        }
        .task(id: isPlaying) {
            guard isPlaying else { return }
            let frameNs: UInt64 = 33_333_333 // ~30 fps
            while isPlaying && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: frameNs)
                if Task.isCancelled { break }
                if seqPos < sequence.count - 1 {
                    seqPos += 1
                } else {
                    isPlaying = false
                }
            }
        }
    }

    private func spriteFrame(at index: Int) -> CGImage? {
        let frames = spriteCache.frames
        guard !frames.isEmpty else { return nil }
        let safeIdx = min(frames.count - 1, max(0, index))
        return frames[safeIdx]
    }

    private func playTransition(to on: Bool, fromUser: Bool) {
        lastSyncOn = on
        let nextSeq = on ? SakugaToggleSprites.onSequence : SakugaToggleSprites.offSequence
        sequence = nextSeq
        if isCalm {
            seqPos = max(0, nextSeq.count - 1)
            isPlaying = false
        } else {
            seqPos = 0
            isPlaying = true
            if fromUser && fireImpactBurst {
                if on {
                    fx?.triggerHighImpact(rect: stageRect.rect, word: .don)
                } else {
                    fx?.triggerMediumImpact(rect: stageRect.rect, word: .kachi)
                }
            }
        }
    }
}

// MARK: - 2b. SakugaCompactToggle (Lightweight Vector Capsule Toggle)

/// Lightweight Paper & Ink capsule toggle for dense lists and settings (no sprites, smoke, or SFX).
public struct SakugaCompactToggle: View {
    @Binding var isOn: Bool
    var label: String

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    public init(isOn: Binding<Bool>, label: String = L("Переключатель")) {
        _isOn = isOn
        self.label = label
    }

    private var isCalm: Bool { quietMode || reduceMotion }

    public var body: some View {
        Button {
            guard isEnabled else { return }
            withAnimation(isCalm ? .easeOut(duration: 0.1) : .spring(response: 0.24, dampingFraction: 0.62)) {
                isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? SakugaTheme.primary : SakugaTheme.track)
                    .frame(width: 38, height: 22)
                    .overlay(
                        Capsule()
                            .strokeBorder(SakugaTheme.ink, lineWidth: 1.8)
                    )
                    .background(
                        Capsule()
                            .fill(SakugaTheme.softShadow)
                            .offset(x: 1.5, y: 2)
                    )

                Circle()
                    .fill(SakugaTheme.card)
                    .frame(width: 16, height: 16)
                    .overlay(Circle().strokeBorder(SakugaTheme.ink, lineWidth: 1.8))
                    .padding(3)
            }
            .padding(.trailing, 1.5)
            .padding(.bottom, 2)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.45)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? L("Включено") : L("Отключено"))
    }
}

// MARK: - 3. SakugaCheckbox

public struct SakugaCheckbox: View {
    @Binding var isChecked: Bool
    var label: String?
    var lightMode: Bool

    @Environment(\.sakugaFX) private var fx
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    @State private var stageRect = StageFrameBox()
    @State private var boxScale: CGFloat = 1.0
    @State private var boxRotation: Double = 0.0
    @State private var trimEnd: CGFloat = 0.0

    public init(isChecked: Binding<Bool>, label: String? = nil, lightMode: Bool = true) {
        _isChecked = isChecked
        self.label = label
        self.lightMode = lightMode
    }

    private var isCalm: Bool { quietMode || reduceMotion }

    public var body: some View {
        Button {
            guard isEnabled else { return }
            let next = !isChecked
            isChecked = next
            animateChange(checked: next)
        } label: {
            HStack(spacing: 8) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(SakugaTheme.card)
                        .frame(width: 20, height: 20)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(SakugaTheme.ink, lineWidth: 2)
                        )
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(SakugaTheme.softShadow)
                                .offset(x: 2, y: 2.5)
                        )

                    CheckmarkShape()
                        .trim(from: 0, to: trimEnd)
                        .stroke(SakugaTheme.ink, style: StrokeStyle(lineWidth: 2.8, lineCap: .round, lineJoin: .round))
                        .frame(width: 12, height: 12)
                }
                .scaleEffect(boxScale)
                .rotationEffect(.degrees(boxRotation))
                .sakugaStageFrame(stageRect)

                if let label {
                    Text(label)
                        .font(VGTokens.Typography.body)
                        .foregroundStyle(SakugaTheme.ink)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .opacity(isEnabled ? 1.0 : 0.45)
        .onAppear {
            trimEnd = isChecked ? 1.0 : 0.0
        }
        .onChange(of: isChecked) { _, next in
            withAnimation(.easeOut(duration: isCalm ? 0.08 : 0.22)) {
                trimEnd = next ? 1.0 : 0.0
            }
        }
        .accessibilityLabel(label ?? L("Выбрать"))
        .accessibilityValue(isChecked ? L("Выбрано") : L("Не выбрано"))
    }

    private func animateChange(checked: Bool) {
        if !isCalm {
            fx?.triggerCheckbox(rect: stageRect.rect, checked: checked, light: lightMode)
            boxScale = 0.72
            boxRotation = 6.0
            withAnimation(.spring(response: 0.28, dampingFraction: 0.45)) {
                boxScale = 1.0
                boxRotation = 0.0
            }
        }
        withAnimation(.easeOut(duration: isCalm ? 0.08 : 0.22)) {
            trimEnd = checked ? 1.0 : 0.0
        }
    }
}

private struct CheckmarkShape: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.minX + rect.width * 0.12, y: rect.minY + rect.height * 0.55))
        p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.42, y: rect.minY + rect.height * 0.85))
        p.addLine(to: CGPoint(x: rect.minX + rect.width * 0.90, y: rect.minY + rect.height * 0.18))
        return p
    }
}

// MARK: - 4. SakugaTabs

public struct SakugaTabItem<ID: Hashable>: Identifiable {
    public let id: ID
    public let title: String

    public init(id: ID, title: String) {
        self.id = id
        self.title = title
    }
}

public struct SakugaTabs<ID: Hashable>: View {
    let items: [SakugaTabItem<ID>]
    @Binding var selection: ID
    var compact: Bool
    let inline: Bool

    @Namespace private var tabNamespace
    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false

    @State private var itemRects: [ID: CGRect] = [:]

    public init(items: [SakugaTabItem<ID>], selection: Binding<ID>, compact: Bool = false, inline: Bool = false) {
        self.inline = inline
        self.items = items
        _selection = selection
        self.compact = compact
    }

    private var isCalm: Bool { quietMode || reduceMotion }

    public var body: some View {
        HStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                let isSelected = item.id == selection
                Button {
                    guard selection != item.id else { return }
                    let oldIdx = items.firstIndex(where: { $0.id == selection }) ?? 0
                    let dir: CGFloat = index >= oldIdx ? 1 : -1
                    withAnimation(isCalm ? .easeInOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.82)) {
                        selection = item.id
                    }
                    if !isCalm, !inline, let rect = itemRects[item.id] {
                        fx?.triggerTabLand(rect: rect, direction: dir)
                    }
                } label: {
                    Text(item.title)
                        .font(compact
                            ? (isSelected ? VGTokens.Typography.tabLabelCompactSelected : VGTokens.Typography.tabLabelCompact)
                            : (isSelected ? VGTokens.Typography.tabLabelSelected : VGTokens.Typography.tabLabel))
                        .foregroundStyle(isSelected ? SakugaTheme.card : SakugaTheme.ink)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, inline ? VGPrimitives.Space.s8 : (compact ? 10 : 14))
                        .padding(.vertical, compact ? 5 : 7)
                        .contentShape(Capsule())
                        .background {
                            if isSelected {
                                Capsule()
                                    .fill(SakugaTheme.ink)
                                    .matchedGeometryEffect(id: "sakugaTabIndicator", in: tabNamespace)
                            }
                        }
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .help(item.title)
                .background {
                    if !inline {
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { itemRects[item.id] = geo.frame(in: .named("sakugaStage")) }
                                .onChange(of: geo.frame(in: .named("sakugaStage"))) { _, f in itemRects[item.id] = f }
                        }
                    }
                }
            }
        }
        .padding(3)
        .background(
            Capsule()
                .fill(inline ? SakugaTheme.surface2 : SakugaTheme.card)
        )
        .overlay(
            Capsule()
                .strokeBorder(inline ? SakugaTheme.divider : SakugaTheme.ink, lineWidth: inline ? 1 : SakugaTheme.Metrics.borderWidth)
        )
        .background(
            Capsule()
                .fill(inline ? Color.clear : SakugaTheme.softShadow)
                .offset(x: 2, y: 3)
        )
    }
}

// MARK: - 5. SakugaProgress (Surge Bar + Leading Storm Cloud)

struct SakugaWindowVisibilityProbe: NSViewRepresentable {
    @Binding var isWindowVisible: Bool

    func makeNSView(context: Context) -> VisibilityTrackingNSView {
        let view = VisibilityTrackingNSView()
        view.onVisibilityChanged = { visible in
            if isWindowVisible != visible {
                isWindowVisible = visible
            }
        }
        return view
    }

    func updateNSView(_ nsView: VisibilityTrackingNSView, context: Context) {
        nsView.onVisibilityChanged = { visible in
            if isWindowVisible != visible {
                isWindowVisible = visible
            }
        }
    }

    final class VisibilityTrackingNSView: NSView {
        var onVisibilityChanged: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []

        private func removeObservers() {
            for obs in observers {
                NotificationCenter.default.removeObserver(obs)
            }
            observers.removeAll()
        }

        private func computeVisible(_ win: NSWindow?) -> Bool {
            guard let win else { return false }
            return !NSApp.isHidden && !win.isMiniaturized && win.occlusionState.contains(.visible)
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            removeObservers()
            guard let win = window else {
                DispatchQueue.main.async { [weak self] in
                    self?.onVisibilityChanged?(false)
                }
                return
            }
            let currentVisible = computeVisible(win)
            DispatchQueue.main.async { [weak self] in
                self?.onVisibilityChanged?(currentVisible)
            }
            let notify: (Notification) -> Void = { [weak self, weak win] _ in
                guard let self else { return }
                self.onVisibilityChanged?(self.computeVisible(win))
            }
            let windowNames: [Notification.Name] = [
                NSWindow.didChangeOcclusionStateNotification,
                NSWindow.didMiniaturizeNotification,
                NSWindow.didDeminiaturizeNotification,
            ]
            for name in windowNames {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: win, queue: .main, using: notify))
            }
            let appNames: [Notification.Name] = [
                NSApplication.didHideNotification,
                NSApplication.didUnhideNotification,
            ]
            for name in appNames {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: NSApp, queue: .main, using: notify))
            }
        }

        deinit {
            removeObservers()
        }
    }
}

public struct SakugaProgress: View {
    var progress: Double?
    var label: String
    var paused: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @State private var isWindowVisible: Bool = true

    public init(progress: Double? = nil, label: String = L("Подключение…"), paused: Bool = false) {
        self.progress = progress
        self.label = label
        self.paused = paused
    }

    private var isAnimationPaused: Bool {
        quietMode || reduceMotion || paused || progress != nil || !isWindowVisible
    }

    /// Indeterminate sweep: a segment of `segmentFraction` track widths enters at the left edge and
    /// leaves at the right edge every `period` seconds, eased so it never jumps or reverses.
    /// Returns the segment's leading edge as a fraction of the track width (may be < 0 or > 1).
    nonisolated static let segmentFraction: Double = 0.34
    nonisolated static let sweepPeriod: Double = 1.5

    nonisolated static func sweepLeadingEdge(at time: TimeInterval) -> Double {
        let phase = time.truncatingRemainder(dividingBy: sweepPeriod) / sweepPeriod
        let positive = phase < 0 ? phase + 1 : phase
        let eased = positive < 0.5 ? 2 * positive * positive : 1 - pow(-2 * positive + 2, 2) / 2
        return -segmentFraction + eased * (1 + segmentFraction)
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(label)
                    .font(VGTokens.Typography.progressLabel)
                    .foregroundStyle(SakugaTheme.ink)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer()
                if let progress {
                    Text("\(Int(SakugaMath.clamp(progress, 0, 1) * 100))%")
                        .font(VGTokens.Typography.progressPercent)
                        .foregroundStyle(SakugaTheme.accentText)
                        .monospacedDigit()
                        .contentTransition(.numericText())
                }
            }

            GeometryReader { geo in
                let w = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(SakugaTheme.card)

                    if let progress {
                        // Determinate: width eases toward each new value instead of snapping.
                        fill(width: max(14, w * CGFloat(SakugaMath.clamp(progress, 0.02, 1.0))))
                            .animation(reduceMotion ? nil : .easeOut(duration: 0.35), value: progress)
                    } else if isAnimationPaused {
                        fill(width: w * 0.5)
                    } else {
                        // Display-synced (no frame cap); only the offset changes per frame, never layout.
                        TimelineView(.animation(paused: isAnimationPaused)) { timeline in
                            let lead = Self.sweepLeadingEdge(at: timeline.date.timeIntervalSinceReferenceDate)
                            fill(width: w * CGFloat(Self.segmentFraction))
                                .offset(x: w * CGFloat(lead))
                        }
                    }
                }
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(SakugaTheme.ink, lineWidth: 2))
            }
            .frame(height: 16)
        }
        .background(SakugaWindowVisibilityProbe(isWindowVisible: $isWindowVisible))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(progress.map { "\(Int(SakugaMath.clamp($0, 0, 1) * 100))%" } ?? "")
    }

    private func fill(width: CGFloat) -> some View {
        Capsule()
            .fill(SakugaTheme.accent)
            .frame(width: width)
            .overlay(alignment: .topLeading) {
                // Comic specular highlight
                HStack(spacing: 4) {
                    RoundedRectangle(cornerRadius: 1)
                        .fill(VGTokens.Colors.textOnAccent.opacity(0.9))
                        .frame(width: 9, height: 5)
                        .rotationEffect(.degrees(-20))
                    RoundedRectangle(cornerRadius: 1)
                        .fill(VGTokens.Colors.textOnAccent.opacity(0.9))
                        .frame(width: 5, height: 5)
                        .rotationEffect(.degrees(-20))
                }
                .padding(.leading, 10)
                .padding(.top, 3)
            }
            .clipShape(Capsule())
            .overlay(Capsule().strokeBorder(SakugaTheme.ink, lineWidth: 2))
    }
}

public struct SakugaCompactSpinner: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode: Bool = false
    @State private var isWindowVisible: Bool = true

    public init() {}

    private var isCalm: Bool { quietMode || reduceMotion }

    public var body: some View {
        TimelineView(.animation(paused: isCalm || !isWindowVisible)) { timeline in
            let angle = isCalm ? 45.0 : (timeline.date.timeIntervalSinceReferenceDate * 300.0)
                .truncatingRemainder(dividingBy: 360.0)
            ZStack {
                Circle()
                    .stroke(SakugaTheme.ink.opacity(0.22), lineWidth: 2)
                Circle()
                    .trim(from: 0.08, to: 0.68)
                    .stroke(SakugaTheme.accent, style: StrokeStyle(lineWidth: 2.2, lineCap: .round))
                    .rotationEffect(.degrees(angle))
            }
            .frame(width: 12, height: 12)
        }
        .background(SakugaWindowVisibilityProbe(isWindowVisible: $isWindowVisible))
    }
}
