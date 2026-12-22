import SwiftUI

// Native ports of two sakuga-vfx components (finktheartist/sakuga-vfx):
// `<sakuga-star-rating>` (combo-slash 5-star rating) and `<sakuga-hold-button>` (power-charge, MIT — `SakugaVFXNotice`)
// hold-to-confirm). The beats, timings, springs and effects follow the web originals; effects that
// sit behind the control there (`backLayer()`) are drawn on a local `SakugaBackLayer` here.
// Quiet mode and Reduce Motion drop every effect and spring; the state still changes.

/// A private effects canvas behind a control, larger than it so effects can spread around it
/// (the web core's `backLayer()`). Coordinates: the control's frame is `(pad, pad, width, height)`.
struct SakugaBackLayer: View {
    @MainActor
    final class Holder: ObservableObject {
        let engine = SakugaFXEngine()
    }

    @ObservedObject var holder: Holder
    let pad: CGFloat

    var body: some View {
        SakugaCanvasLayer(engine: holder.engine)
            .padding(-pad)
            .accessibilityHidden(true)
    }
}

/// Spring "kick": jump to `from` without animation, then spring back to 1 (`Spring.x = from; to = 1`).
@MainActor
private func sakugaKick(_ set: @escaping (Double) -> Void, from: Double, stiffness: Double, damping: Double, calm: Bool) {
    guard !calm else { set(1); return }
    var jump = Transaction()
    jump.disablesAnimations = true
    withTransaction(jump) { set(from) }
    DispatchQueue.main.async {
        withAnimation(.interpolatingSpring(stiffness: stiffness, damping: damping)) { set(1) }
    }
}

/// A state beat on the wall clock. `SakugaFXEngine.later` advances only while its canvas renders
/// (a hidden or occluded window renders nothing), so it may schedule effects but never state.
@MainActor
private func sakugaBeat(ms: Double, _ action: @escaping @MainActor () -> Void) {
    DispatchQueue.main.asyncAfter(deadline: .now() + ms / 1000) { action() }
}

// MARK: - Star rating

private struct SakugaStarShape: Shape {
    func path(in rect: CGRect) -> Path {
        // star-rating.js STAR_D on a 24×24 box, made absolute.
        let pts: [(Double, Double)] = [
            (12, 1.8), (15.1, 8.1), (22.1, 9.1), (17.1, 14), (18.3, 21),
            (12, 17.7), (5.7, 21), (6.9, 14), (1.9, 9.1), (8.9, 8.1),
        ]
        let sx = rect.width / 24, sy = rect.height / 24
        var p = Path()
        for (i, q) in pts.enumerated() {
            let pt = CGPoint(x: rect.minX + q.0 * sx, y: rect.minY + q.1 * sy)
            if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
        }
        p.closeSubpath()
        return p
    }
}

/// Combo-slash 5-star rating: hover charge → Z-slash → (5 stars) cross-nova → rated.
struct SakugaStarRating: View {
    @Binding var value: Int

    @Environment(\.sakugaFX) private var fx
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode = false
    @StateObject private var back = SakugaBackLayer.Holder()

    @State private var shown = 0
    @State private var hover = 0
    @State private var seq = 0
    @State private var rectBox = StageFrameBox()
    @State private var sy = 1.0
    @State private var pop = 1.0
    @State private var starScale: [Double] = Array(repeating: 1, count: 5)

    private static let backPad: CGFloat = 120
    private static let starSize: CGFloat = 32
    private static let gap: CGFloat = 4
    private static let hPad: CGFloat = 14

    private var calm: Bool { quietMode || reduceMotion }

    var body: some View {
        HStack(spacing: Self.gap) {
            ForEach(1...5, id: \.self) { i in
                Button { rate(i) } label: {
                    SakugaStarShape()
                        .fill(fillColor(i))
                        .overlay(SakugaStarShape().stroke(SakugaTheme.ink, style: StrokeStyle(lineWidth: 2.3, lineJoin: .round)))
                        .frame(width: 26, height: 26)
                        .frame(width: Self.starSize, height: Self.starSize)
                        .contentShape(Rectangle())
                        .scaleEffect(starScale[i - 1])
                }
                .buttonStyle(.plain)
                .onHover { inside in
                    if inside { setHover(i) } else if hover == i { setHover(0) }
                }
                .accessibilityLabel(L("%@ из 5", "\(i)"))
                .accessibilityAddTraits(i == value ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
        .padding(.horizontal, Self.hPad)
        .background(Capsule(style: .continuous).fill(SakugaTheme.card))
        .overlay(Capsule(style: .continuous).strokeBorder(SakugaTheme.ink, lineWidth: SakugaTheme.Metrics.borderWidth))
        .background(
            Capsule(style: .continuous)
                .fill(SakugaTheme.softShadow)
                .offset(SakugaTheme.Metrics.shadowOffset)
        )
        .background(SakugaBackLayer(holder: back, pad: Self.backPad))
        .scaleEffect(x: (1 + (1 - sy) * 0.2) * pop, y: sy * pop)
        .sakugaStageFrame(rectBox)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L("Оценка"))
        .onAppear { shown = value; back.engine.isCalm = calm }
        .onChange(of: calm) { _, c in back.engine.isCalm = c }
        .onChange(of: value) { _, v in if v != shown && seq == 0 { shown = v } }
    }

    private func fillColor(_ i: Int) -> Color {
        if i <= shown { return SakugaTheme.accent }
        if i <= hover { return SakugaTheme.softShadow }
        return SakugaTheme.card
    }

    /// Center of star `i` (1-based) in stage coordinates.
    private func starCenter(_ i: Int) -> CGPoint {
        let rect = rectBox.rect
        return CGPoint(x: rect.minX + Self.hPad + Self.starSize / 2 + CGFloat(i - 1) * (Self.starSize + Self.gap), y: rect.midY)
    }

    // Beat 2: hover charge — lavender stars, a star pop and a wind swoosh under the pill.
    private func setHover(_ n: Int) {
        guard n != hover else { return }
        hover = n
        guard n > 0, !calm else { return }
        let rect = rectBox.rect
        sakugaKick({ starScale[n - 1] = $0 }, from: 1.22, stiffness: 520, damping: 13, calm: calm)
        back.engine.swoosh(x: Self.backPad + rect.width / 2, y: Self.backPad + rect.height / 2, w: rect.width)
    }

    private func rate(_ val: Int) {
        value = val
        hover = 0
        seq += 1
        let n = seq
        guard !calm, let fx else { shown = val; return }

        let rect = rectBox.rect
        let c = CGPoint(x: rect.midX, y: rect.midY)
        // Beat 3: Z-slash chain across the stars + シャキン.
        sakugaKick({ sy = $0 }, from: 0.82, stiffness: 500, damping: 15, calm: calm)
        sakugaKick({ pop = $0 }, from: 1.12, stiffness: 360, damping: 13, calm: calm)
        for i in 0..<val { sakugaKick({ starScale[i] = $0 }, from: 1.32, stiffness: 520, damping: 13, calm: calm) }
        fx.zSlash(x: c.x, y: c.y, w: rect.width, h: rect.height, life: 0.20)
        fx.sfx(.shakin, x: c.x + 2, y: c.y - 68, size: 122, rot: -0.09, life: 0.20)

        // Beat 4: stamp; five stars get the cross-nova. A wall-clock beat, not the effects clock:
        // that one runs only while the window draws, and the state must change regardless.
        sakugaBeat(ms: 210) {
            guard n == seq else { return }
            shown = val
            sakugaKick({ sy = $0 }, from: 0.86, stiffness: 500, damping: 15, calm: calm)
            sakugaKick({ pop = $0 }, from: 1.14, stiffness: 360, damping: 13, calm: calm)
            let tip = starCenter(max(1, val))
            let rect = rectBox.rect
            let w = rect.width
            if val >= 5 {
                let bc = CGPoint(x: Self.backPad + w / 2, y: Self.backPad + rect.height / 2)
                fx.starNova(x: tip.x + 6, y: tip.y, r: 84, life: 0.28)
                fx.puff(x: c.x - w * 0.44, y: c.y + 32, n: 4, size: 15, vx: -26, vy: 10, life: 0.28)
                back.engine.puff(x: bc.x - w * 0.42, y: bc.y - 32, n: 3, size: 9, vx: -14, vy: -8, life: 0.26)
                back.engine.puff(x: bc.x + w * 0.48, y: bc.y - 34, n: 4, size: 14, vx: 24, vy: -12, life: 0.28)
                fx.puff(x: c.x + w * 0.46, y: c.y + 32, n: 3, size: 9, vx: 18, vy: 8, life: 0.26)
                fx.shards(x: c.x, y: c.y + 24, n: 4, speed: 125, size: 5.5, life: 0.28, dir: .pi / 2, arc: 1.6, grav: 120)
                fx.sfx(.kiraan, x: c.x - 4, y: c.y - 72, size: 132, rot: -0.08, life: 0.27)
            } else {
                fx.kira(x: tip.x + 12, y: tip.y - 16, r: 24, life: 0.42)
            }
            // Beat 5: rated — two small sparkles at the top-right.
            fx.later(ms: 320) {
                guard n == seq else { return }
                let tr = CGPoint(x: rectBox.rect.maxX, y: rectBox.rect.minY)
                fx.kira(x: tr.x - 4, y: tr.y - 14, r: 14, life: 0.80)
                fx.later(ms: 55) { fx.kira(x: tr.x + 12, y: tr.y - 2, r: 8.5, life: 0.65) }
            }
        }
    }
}

// MARK: - Hold button

/// Power-charge hold-to-confirm: charging → critical → release shatter → done.
/// `onConfirm` fires only after a full charge (~1 s of holding). Space/Return and the accessibility
/// action run the charge on their own, as the web original's keyboard path does.
struct SakugaHoldButton: View {
    let label: String
    let doneLabel: String
    let hint: String
    var minWidth: CGFloat = 196
    var height: CGFloat = 54
    /// Same size, font, corner and shadow as a compact `SakugaButton`, so it sits level with one.
    /// Width is reserved for its widest state, so the label does not jump while charging.
    var compact: Bool = false
    /// Shown on the button after a click instead of a hold (compact: the hint stays in the tooltip).
    var shortHint: String? = nil
    /// The confirmed work is still running: keep showing `doneLabel`; when it ends, return to the label.
    var isBusy: Bool = false
    let onConfirm: () -> Void

    @Environment(\.sakugaFX) private var fx
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("sakugaQuietMode") private var quietMode = false
    @StateObject private var back = SakugaBackLayer.Holder()

    private enum Phase { case idle, charging, inverted, done }

    @State private var phase: Phase = .idle
    @State private var charge = 0.0
    @State private var jit = 0.0
    @State private var critical = false
    @State private var showHint = false
    @State private var rectBox = StageFrameBox()
    @State private var sy = 1.0
    @State private var pop = 1.0
    @State private var heldSquash = 1.0
    @State private var loop: Task<Void, Never>?
    @State private var seq = 0
    @State private var busy = false

    private static let backPad: CGFloat = 150
    private var calm: Bool { quietMode || reduceMotion }
    private var radius: CGFloat { compact ? SakugaTheme.Metrics.controlRadius : SakugaTheme.Metrics.controlRadius + 4 }
    private var shadowOffset: CGSize { compact ? SakugaTheme.Metrics.compactShadowOffset : SakugaTheme.Metrics.shadowOffset }
    private var labelFont: Font { compact ? VGTokens.Typography.buttonLabelCompact : .system(size: 15, weight: .heavy) }
    private var tapHint: String { shortHint ?? hint }

    var body: some View {
        let holding = phase == .charging
        let vibX = holding && !calm ? sin(jit) * (1.2 + charge * 2.8) : 0
        let vibY = holding && !calm ? cos(jit * 1.3) * (0.8 + charge * 1.8) : 0
        let y = sy * heldSquash

        // The label sizes the button; the charge fill and the cracks only decorate it.
        sizedLabel
        .background {
            if critical {
                HoldButtonCracksShape()
                    .stroke(SakugaTheme.accent, style: StrokeStyle(lineWidth: 3.4, lineCap: .round, lineJoin: .round))
            }
        }
        .background(alignment: .leading) {
            GeometryReader { geo in
                Rectangle()
                    .fill(SakugaTheme.softShadow)
                    .frame(width: geo.size.width * (phase == .inverted ? 0 : charge))
            }
        }
        .background(phase == .inverted ? SakugaTheme.ink : SakugaTheme.card)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(SakugaTheme.ink, lineWidth: SakugaTheme.Metrics.borderWidth))
        .background(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(SakugaTheme.softShadow)
                .offset(shadowOffset)
        )
        .background(SakugaBackLayer(holder: back, pad: Self.backPad))
        .scaleEffect(x: (1 + (1 - y) * 0.24) * pop, y: y * pop)
        .offset(x: vibX, y: vibY)
        .opacity(isEnabled ? 1 : 0.45)
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in if !busy && (phase == .idle || phase == .done) { startHold(rate: 1.05) } }
                .onEnded { _ in endHold() }
        )
        .focusable(isEnabled)
        .onKeyPress(keys: [.space, .return]) { _ in
            guard isEnabled, !busy, phase == .idle || phase == .done else { return .ignored }
            startHold(rate: 1.85)
            return .handled
        }
        .sakugaStageFrame(rectBox)
        .help(hint)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityHint(hint)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { if isEnabled && !busy && (phase == .idle || phase == .done) { startHold(rate: 1.85) } }
        .onAppear { back.engine.isCalm = calm; busy = isBusy }
        .onChange(of: calm) { _, c in back.engine.isCalm = c }
        .onChange(of: isEnabled) { _, enabled in if !enabled && phase == .charging { endHold() } }
        .onChange(of: isBusy) { _, nowBusy in
            busy = nowBusy
            if !nowBusy && phase == .done { phase = .idle }
        }
        .onDisappear { loop?.cancel() }
    }

    @ViewBuilder private var sizedLabel: some View {
        if compact {
            // Hidden copies of every state reserve the widest one.
            ZStack {
                Group {
                    Text(label)
                    Text(tapHint)
                    Text("100%").monospacedDigit()
                    HStack(spacing: 5) { Image(systemName: "checkmark"); Text(doneLabel) }
                }
                .font(labelFont)
                .lineLimit(1)
                .hidden()
                labelContent
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
        } else {
            labelContent
                .padding(.horizontal, 20)
                .frame(minWidth: minWidth)
                .frame(height: height)
        }
    }

    @ViewBuilder private var labelContent: some View {
        HStack(spacing: compact ? 5 : 8) {
            switch phase {
            case .inverted:
                Image(systemName: "arrowtriangle.down.fill")
                    .font(compact ? VGTokens.Typography.buttonIconCompact : .system(size: 14, weight: .heavy))
                    .foregroundStyle(SakugaTheme.softShadow)
            case .done:
                Image(systemName: "checkmark")
                    .font(compact ? VGTokens.Typography.buttonIconCompact : .system(size: 15, weight: .black))
                    .foregroundStyle(SakugaTheme.accent)
                Text(doneLabel)
            case .charging:
                Text("\(Int((charge * 100).rounded()))%").monospacedDigit()
            case .idle:
                Text(showHint ? tapHint : label)
            }
        }
        .font(labelFont)
        .foregroundStyle(SakugaTheme.ink)
        .lineLimit(1)
    }

    /// hold-button.js cracks, scaled from a 200×54 box.
    private struct HoldButtonCracksShape: Shape {
        func path(in rect: CGRect) -> Path {
            let segments: [[(Double, Double)]] = [
                [(0, 24), (26, 20), (38, 29), (56, 19)], [(26, 20), (42, 0)], [(38, 29), (30, 54)],
                [(200, 30), (170, 25), (154, 33), (138, 22)], [(170, 25), (156, 0)], [(154, 33), (166, 54)],
            ]
            let w = Double(rect.width), h = Double(rect.height)
            var p = Path()
            for seg in segments {
                for (i, q) in seg.enumerated() {
                    let pt = CGPoint(x: q.0 / 200 * w, y: q.1 / 54 * h)
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
            }
            return p
        }
    }

    private func startHold(rate: Double) {
        guard isEnabled else { return }
        seq += 1
        phase = .charging
        charge = 0
        critical = false
        showHint = false
        heldSquash = 1
        let n = seq
        var firedSuction = false
        loop?.cancel()
        loop = Task { @MainActor in
            var last = Date()
            while !Task.isCancelled, n == seq, phase == .charging {
                try? await Task.sleep(nanoseconds: 16_000_000)
                let now = Date()
                let dt = min(now.timeIntervalSince(last), 1.0 / 20.0)
                last = now
                guard n == seq, phase == .charging else { break }
                charge = min(1, charge + dt * rate)
                jit += dt * 48
                if charge >= 0.22 && !firedSuction {
                    firedSuction = true
                    chargeEffects()
                }
                if charge >= 0.74 && !critical {
                    critical = true
                    criticalEffects()
                }
                if charge >= 1 {
                    release()
                    break
                }
            }
        }
    }

    private func endHold() {
        guard phase == .charging else { return }
        loop?.cancel()
        seq += 1
        let wasTap = charge < 0.22
        phase = .idle
        charge = 0
        critical = false
        withAnimation(calm ? nil : .interpolatingSpring(stiffness: 520, damping: 14)) { heldSquash = 1 }
        if wasTap {
            // A click instead of a hold: say how this button works, then return to the label.
            showHint = true
            let n = seq
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { if n == seq { showHint = false } }
        }
    }

    // Charging (22 %): suction lines, rocks pulled in, ギギギ.
    private func chargeEffects() {
        guard !calm, let fx else { return }
        let rect = rectBox.rect
        let c = CGPoint(x: rect.midX, y: rect.midY)
        fx.suctionLines(x: c.x, y: c.y, rx: rect.width * 0.46, ry: rect.height * 0.46, n: 18, len: 42, life: 0.20)
        for (ox, oy) in [(-78.0, -42.0), (78, -46), (-72, 46), (80, 44)] {
            fx.pebble(x: c.x + ox, y: c.y + oy, size: SakugaMath.rnd(8.5, 11.5), vy: oy > 0 ? -38 : 34, drift: ox > 0 ? -36 : 36, life: 0.22)
        }
        fx.sfx(.gigigi, x: c.x + 4, y: c.y - 62, size: 112, rot: -0.06, life: 0.22)
    }

    // Critical (74 %): tight squash held while charging, stress cracks, tension ticks.
    private func criticalEffects() {
        if !calm {
            var jump = Transaction()
            jump.disablesAnimations = true
            withTransaction(jump) { heldSquash = 0.84 }
            DispatchQueue.main.async {
                withAnimation(.interpolatingSpring(stiffness: 520, damping: 14)) { heldSquash = 0.88 }
            }
        }
        guard !calm, let fx else { return }
        let rect = rectBox.rect
        let c = CGPoint(x: rect.midX, y: rect.midY), hw = rect.width * 0.48
        fx.ticks(x: c.x - hw, y: c.y - 28, n: 2, r: 6, len: 18, dir: -2.35, life: 0.16)
        fx.ticks(x: c.x + hw, y: c.y - 28, n: 2, r: 6, len: 18, dir: -0.78, life: 0.16)
        fx.ticks(x: c.x - hw, y: c.y + 28, n: 2, r: 6, len: 18, dir: 2.35, life: 0.16)
        fx.ticks(x: c.x + hw, y: c.y + 28, n: 2, r: 6, len: 18, dir: 0.78, life: 0.16)
    }

    // Release shatter, then done.
    private func release() {
        let n = seq
        critical = false
        heldSquash = 1
        charge = 1
        busy = true
        phase = calm ? .done : .inverted
        onConfirm()
        guard !calm, let fx else { return }

        sakugaKick({ sy = $0 }, from: 0.68, stiffness: 520, damping: 14, calm: calm)
        sakugaKick({ pop = $0 }, from: 1.24, stiffness: 340, damping: 12, calm: calm)
        let rect = rectBox.rect
        let c = CGPoint(x: rect.midX, y: rect.midY)
        back.engine.inkBurst(x: Self.backPad + rect.width / 2, y: Self.backPad + rect.height / 2, r: 128, spikes: 14, life: 0.28, doubleLayer: true)
        fx.ring(x: c.x, y: c.y, rx: 108, ry: 34, rot: -0.34, life: 0.28, w: 12)
        fx.smokePlume(x: c.x, y: c.y, ang: -0.78, startR: 48, len: 108, headR: 26, life: 0.28)
        fx.smokePlume(x: c.x, y: c.y, ang: 2.36, startR: 48, len: 108, headR: 26, life: 0.28)
        fx.shards(x: c.x, y: c.y, n: 6, speed: 245, size: 9, life: 0.30, arc: SakugaMath.tau, grav: 220)
        fx.shards(x: c.x, y: c.y, n: 6, speed: 240, size: 6, life: 0.28, dir: 0, arc: SakugaMath.tau, grav: 160)
        fx.sfx(.zubaan, x: c.x + 2, y: c.y - 84, size: 158, rot: -0.07, life: 0.28)

        sakugaBeat(ms: 320) {
            guard n == seq else { return }
            // The work may already have failed and ended: then go straight back to the label.
            phase = busy ? .done : .idle
            charge = 0
            sakugaKick({ sy = $0 }, from: 1.12, stiffness: 520, damping: 14, calm: calm)
            let rect = rectBox.rect
            let topR = CGPoint(x: rect.maxX, y: rect.minY), botL = CGPoint(x: rect.minX, y: rect.maxY)
            fx.kira(x: topR.x + 12, y: topR.y - 6, r: 19, life: 0.85)
            fx.kira(x: topR.x - 10, y: topR.y - 24, r: 10, life: 0.70)
            fx.kira(x: botL.x - 14, y: botL.y + 10, r: 14, life: 0.80)
            fx.later(ms: 60) { fx.kira(x: botL.x + 10, y: botL.y + 22, r: 8.5, life: 0.64) }
        }
    }
}
