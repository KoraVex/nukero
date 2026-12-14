import SwiftUI
import Observation

/// Environment key providing the nearest SakugaFXEngine for the current window/popover.
private struct SakugaFXEngineKey: EnvironmentKey {
    static let defaultValue: SakugaFXEngine? = nil
}

public extension EnvironmentValues {
    var sakugaFX: SakugaFXEngine? {
        get { self[SakugaFXEngineKey.self] }
        set { self[SakugaFXEngineKey.self] = newValue }
    }
}

/// Global Sakuga VFX particle & manga-lettering engine for a single stage (window or popover).
/// Part of VPNGuard's own Sakuga design system, rendered natively with SwiftUI GraphicsContext;
/// no external runtime or package, so effects can be tuned and extended freely.
@MainActor
@Observable
public final class SakugaFXEngine {
    public private(set) var hasActiveEffects: Bool = false

    public let isPopover: Bool
    @ObservationIgnored public var isCalm: Bool = false

    private struct Particle {
        var t: Double = 0
        let life: Double
        let draw: (inout GraphicsContext, SakugaTheme.CanvasPalette, Double, Double) -> Void
    }

    private struct ScheduledTimer {
        let at: Double
        let action: () -> Void
    }

    @ObservationIgnored private var particles: [Particle] = []
    @ObservationIgnored private var timers: [ScheduledTimer] = []
    @ObservationIgnored private var clockNow: Double = 0
    @ObservationIgnored private var lastFrameDate: Date?
    @ObservationIgnored private var stageSize: CGSize = .zero

    public init(isPopover: Bool = false) {
        self.isPopover = isPopover
    }

    private var scaleFactor: Double { isPopover ? 0.62 : 1.0 }

    /// Clamps an effect origin inside the stage with safe margin so popover edges don't slice bursts.
    func safePoint(_ pt: CGPoint, margin: CGFloat = 24) -> CGPoint {
        let m = isPopover ? max(margin, 44) : margin
        guard stageSize.width > m * 2, stageSize.height > m * 2 else { return pt }
        return CGPoint(
            x: min(stageSize.width - m, max(m, pt.x)),
            y: min(stageSize.height - m, max(m, pt.y))
        )
    }

    private func clampX(_ x: Double, padding: Double = 16) -> Double {
        guard isPopover, stageSize.width > padding * 2 else { return x }
        return min(Double(stageSize.width) - padding, max(padding, x))
    }

    private func clampY(_ y: Double, padding: Double = 18) -> Double {
        guard isPopover, stageSize.height > padding * 2 else { return y }
        return min(Double(stageSize.height) - padding, max(padding, y))
    }

    public func updateStageSize(_ size: CGSize) {
        stageSize = size
    }

    public func later(ms: Double, _ action: @escaping () -> Void) {
        guard !isCalm else { return }
        timers.append(ScheduledTimer(at: clockNow + ms / 1000.0, action: action))
        if !hasActiveEffects {
            lastFrameDate = nil
            hasActiveEffects = true
        }
    }

    private func add(life: Double, _ draw: @escaping (inout GraphicsContext, SakugaTheme.CanvasPalette, Double, Double) -> Void) {
        guard !isCalm else { return }
        particles.append(Particle(life: max(0.01, life), draw: draw))
        if !hasActiveEffects {
            lastFrameDate = nil
            hasActiveEffects = true
        }
    }

    /// Advances simulation and draws all live particles onto the Canvas GraphicsContext.
    public func render(in context: inout GraphicsContext, size: CGSize, date: Date, colorScheme: ColorScheme) {
        stageSize = size
        let dt: Double
        if let last = lastFrameDate {
            dt = SakugaMath.clamp(date.timeIntervalSince(last), 0, 0.034)
        } else {
            dt = 1.0 / 60.0
        }
        lastFrameDate = date

        if !particles.isEmpty || !timers.isEmpty {
            clockNow += dt

            // Fire due timers
            if !timers.isEmpty {
                var remaining: [ScheduledTimer] = []
                var due: [ScheduledTimer] = []
                for t in timers {
                    if t.at <= clockNow { due.append(t) } else { remaining.append(t) }
                }
                if !due.isEmpty {
                    timers = remaining
                    due.sort { $0.at < $1.at }
                    for d in due { d.action() }
                }
            }

            // Advance and filter particles
            var alive: [Particle] = []
            alive.reserveCapacity(particles.count)
            let pal = SakugaTheme.CanvasPalette.resolved(for: colorScheme)

            for var p in particles {
                p.t += dt
                if p.t < p.life {
                    let k = SakugaMath.clamp(p.t / p.life)
                    context.drawLayer { layerCtx in
                        p.draw(&layerCtx, pal, k, p.t)
                    }
                    alive.append(p)
                }
            }
            particles = alive
        }

        if particles.isEmpty && timers.isEmpty && hasActiveEffects {
            lastFrameDate = nil
            Task { @MainActor [weak self] in
                guard let self, self.particles.isEmpty && self.timers.isEmpty else { return }
                self.hasActiveEffects = false
            }
        }
    }

    // MARK: - Core Two-Tone Drawing Primitives

    private func drawBlob(
        in g: inout GraphicsContext,
        pal: SakugaTheme.CanvasPalette,
        circles: [(x: Double, y: Double, r: Double)],
        lineWidth: Double = 1.5,
        lx: Double = -1,
        arcs: Bool = false,
        deep: Double = 1.0
    ) {
        var u = Path()
        for c in circles where c.r > 0.3 {
            u.addEllipse(in: CGRect(x: c.x - c.r, y: c.y - c.r, width: c.r * 2, height: c.r * 2))
        }
        guard !u.isEmpty else { return }

        g.stroke(u, with: .color(pal.line), style: StrokeStyle(lineWidth: lineWidth * 2, lineCap: .round, lineJoin: .round))

        let firstR = circles.first?.r ?? 8.0
        g.drawLayer { clipped in
            clipped.clip(to: u)
            clipped.fill(u, with: .color(pal.shade))
            clipped.translateBy(x: lx * firstR * 0.2 * deep, y: -firstR * 0.26 * deep)
            clipped.fill(u, with: .color(pal.fill))
            if arcs {
                var arcPath = Path()
                for c in circles where c.r > 3.0 {
                    arcPath.addArc(
                        center: CGPoint(x: c.x, y: c.y),
                        radius: c.r,
                        startAngle: .radians(-2.7),
                        endAngle: .radians(-0.5),
                        clockwise: false
                    )
                }
                clipped.stroke(arcPath, with: .color(pal.line), style: StrokeStyle(lineWidth: lineWidth * 0.75, lineCap: .round, lineJoin: .round))
            }
        }
    }

    private func drawShape(
        in g: inout GraphicsContext,
        pal: SakugaTheme.CanvasPalette,
        path: Path,
        lineWidth: Double = 1.5,
        offset: Double = 3.0,
        fill: Color? = nil
    ) {
        g.stroke(path, with: .color(pal.line), style: StrokeStyle(lineWidth: lineWidth * 2, lineCap: .round, lineJoin: .round))
        g.drawLayer { clipped in
            clipped.clip(to: path)
            clipped.fill(path, with: .color(pal.shade))
            clipped.translateBy(x: -offset * 0.7, y: -offset)
            clipped.fill(path, with: .color(fill ?? pal.fill))
        }
    }

    // MARK: - Sakuga Effects

    public func puff(x: Double, y: Double, n: Int = 5, size: Double = 13, vx: Double = 0, vy: Double = -18, life: Double = 0.8, spread: Double = 1.0) {
        let s = size * scaleFactor
        struct Lobe { let a: Double; let d: Double; let r: Double; let ph: Double; let sp: Double }
        var lobes: [Lobe] = (0..<n).map { i in
            Lobe(
                a: (Double(i) / Double(n)) * SakugaMath.tau + SakugaMath.rnd(0.6),
                d: SakugaMath.rnd(0.25, 0.9) * s * spread,
                r: SakugaMath.rnd(0.55, 1.0) * s,
                ph: SakugaMath.rnd(SakugaMath.tau),
                sp: SakugaMath.rnd(0.6, 1.3)
            )
        }
        lobes.insert(Lobe(a: 0, d: 0, r: s, ph: 0, sp: 1), at: 0)

        add(life: life) { [self] g, pal, k, t in
            let grow = SakugaMath.easeBack(SakugaMath.clamp(t / 0.22))
            let die = 1.0 - SakugaMath.easeIn(SakugaMath.clamp((k - 0.55) / 0.45))
            let px = x + vx * scaleFactor * SakugaMath.easeOut(k) * life
            let py = y + vy * scaleFactor * SakugaMath.easeOut(k) * life
            let circles = lobes.map { l in
                let ang = l.a + t * 0.9 * l.sp
                let dist = l.d * (0.5 + SakugaMath.easeOut(k) * 0.9)
                return (
                    x: px + cos(ang) * dist,
                    y: py + sin(ang) * dist - SakugaMath.easeOut(k) * 5.0 * l.sp,
                    r: max(0, l.r * grow * die * (1.0 + sin(t * 9.0 + l.ph) * 0.05))
                )
            }
            self.drawBlob(in: &g, pal: pal, circles: circles, lineWidth: 1.5, lx: 0.5, arcs: s > 6.5, deep: 1.5)
        }
    }

    public func burst(x: Double, y: Double, r: Double = 44, spikes: Int = 13, life: Double = 0.34) {
        let R0 = r * scaleFactor
        let j = (0..<(spikes * 2)).map { $0 % 2 == 1 ? SakugaMath.rnd(0.34, 0.5) : SakugaMath.rnd(0.75, 1.15) }
        let rot = SakugaMath.rnd(SakugaMath.tau)
        let pins = (0..<8).map { i in
            (a: Double(i) / 8.0 * SakugaMath.tau + SakugaMath.rnd(0.5), l: SakugaMath.rnd(1.25, 1.75), w: SakugaMath.rnd(0.03, 0.055))
        }

        func starPath(R: Double, turn: Double, inner: Double) -> Path {
            var p = Path()
            for (i, m) in j.enumerated() {
                let a = rot + turn + (Double(i) / Double(j.count)) * SakugaMath.tau
                let rr = R * (i % 2 == 1 ? m * inner : m)
                let pt = CGPoint(x: x + cos(a) * rr, y: y + sin(a) * rr)
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.closeSubpath()
            return p
        }

        add(life: life) { [self] g, pal, k, _ in
            let R = R0 * SakugaMath.easeOut(SakugaMath.clamp(k / 0.3))
            let hollow = 1.0 + SakugaMath.easeIn(SakugaMath.clamp((k - 0.35) / 0.65)) * 1.3
            let r0 = R * 0.6 * min(1.9, hollow)

            var pinPath = Path()
            for n in pins {
                let l = R * n.l
                guard l > r0 else { continue }
                pinPath.move(to: CGPoint(x: x + cos(n.a - n.w) * r0, y: y + sin(n.a - n.w) * r0))
                pinPath.addLine(to: CGPoint(x: x + cos(n.a) * l, y: y + sin(n.a) * l))
                pinPath.addLine(to: CGPoint(x: x + cos(n.a + n.w) * r0, y: y + sin(n.a + n.w) * r0))
                pinPath.closeSubpath()
            }
            g.fill(pinPath, with: .color(pal.accent))

            let big = starPath(R: R * 1.16, turn: 0.19, inner: hollow)
            g.fill(big, with: .color(pal.shade))
            g.stroke(big, with: .color(pal.line), style: StrokeStyle(lineWidth: 1.2, lineCap: .round, lineJoin: .round))

            self.drawShape(in: &g, pal: pal, path: starPath(R: R * 0.84, turn: 0, inner: hollow), lineWidth: 1.4, offset: 3.0)
        }
    }

    public func shards(x: Double, y: Double, n: Int = 7, speed: Double = 190, size: Double = 5, life: Double = 0.75, dir: Double = -.pi / 2, arc: Double = .pi, grav: Double = 420) {
        let basePts: [(Double, Double)] = [(-1.4, 0.1), (-0.6, -0.7), (1.2, -0.45), (1.5, 0.15), (0.4, 0.75)]
        for _ in 0..<n {
            let a = dir + SakugaMath.rnd(-arc, arc) / 2.0
            let v = speed * scaleFactor * SakugaMath.rnd(0.5, 1.15)
            let s = size * scaleFactor * SakugaMath.rnd(0.6, 1.4)
            let spin = SakugaMath.rnd(-7, 7)
            let pts = basePts.map { ($0.0 * SakugaMath.rnd(0.8, 1.2), $0.1 * SakugaMath.rnd(0.8, 1.2)) }
            let itemLife = life * SakugaMath.rnd(0.7, 1.0)

            add(life: itemLife) { [self] g, pal, k, t in
                let px = x + cos(a) * v * t
                let py = y + sin(a) * v * t + grav * scaleFactor * t * t
                let sc = s * (1.0 - SakugaMath.easeIn(SakugaMath.clamp((k - 0.6) / 0.4)))
                guard sc > 0.2 else { return }

                g.translateBy(x: px, y: py)
                g.rotate(by: .radians(spin * t + a))

                var p = Path()
                for (q, pt) in pts.enumerated() {
                    let cPt = CGPoint(x: pt.0 * sc, y: pt.1 * sc)
                    if q == 0 { p.move(to: cPt) } else { p.addLine(to: cPt) }
                }
                p.closeSubpath()
                self.drawShape(in: &g, pal: pal, path: p, lineWidth: 1.1, offset: sc * 0.45, fill: pal.fill)

                if sc > 2.5 {
                    var facet = Path()
                    facet.move(to: CGPoint(x: pts[1].0 * sc, y: pts[1].1 * sc))
                    facet.addLine(to: CGPoint(x: pts[4].0 * sc, y: pts[4].1 * sc))
                    g.stroke(facet, with: .color(pal.line), style: StrokeStyle(lineWidth: 0.9, lineCap: .round))
                }
            }
        }
    }

    public func slash(x: Double, y: Double, len: Double = 110, ang: Double = -0.5, life: Double = 0.42, thick: Double = 15, color: Color? = nil) {
        let R = len * scaleFactor * 0.9
        let cx = x - cos(ang - .pi / 2) * R * 0.86
        let cy = y - sin(ang - .pi / 2) * R * 0.86
        let a0 = ang - .pi / 2 - 0.62
        let sweep = 1.24
        let T0 = thick * scaleFactor

        add(life: life) { g, pal, k, _ in
            let head = SakugaMath.easeOut(SakugaMath.clamp(k / 0.42))
            let tail = SakugaMath.easeIn(SakugaMath.clamp((k - 0.22) / 0.78))
            guard head - tail >= 0.01 else { return }

            func crescent(T: Double) -> Path {
                var p = Path()
                let N = 26
                for i in 0...N {
                    let u = SakugaMath.lerp(tail, head, Double(i) / Double(N))
                    let a = a0 + sweep * u
                    let pt = CGPoint(x: cx + cos(a) * R, y: cy + sin(a) * R)
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                for i in stride(from: N, through: 0, by: -1) {
                    let q = Double(i) / Double(N)
                    let u = SakugaMath.lerp(tail, head, q)
                    let a = a0 + sweep * u
                    let rr = R - T * pow(sin(q * .pi), 0.7)
                    p.addLine(to: CGPoint(x: cx + cos(a) * rr, y: cy + sin(a) * rr))
                }
                p.closeSubpath()
                return p
            }

            let outer = crescent(T: T0)
            g.fill(outer, with: .color(color ?? pal.accent))
            g.fill(crescent(T: T0 * 0.42), with: .color(pal.fill))
            g.stroke(outer, with: .color(pal.line), style: StrokeStyle(lineWidth: 1.3, lineCap: .round, lineJoin: .round))
        }
    }

    public func lines(x: Double, y: Double, n: Int = 7, dir: Double = .pi, len: Double = 46, spread: Double = 26, life: Double = 0.3) {
        for _ in 0..<n {
            let o = SakugaMath.rnd(-spread, spread) * scaleFactor
            let l = len * scaleFactor * SakugaMath.rnd(0.5, 1.3)
            let d = SakugaMath.rnd(0, 0.25)
            let w = SakugaMath.rnd(1, 2.6)
            add(life: life) { g, pal, k, _ in
                let kk = SakugaMath.clamp((k - d) / (1.0 - d))
                guard kk > 0 else { return }
                let a = SakugaMath.easeOut(kk)
                let b = SakugaMath.easeIn(kk)
                let px = x - sin(dir) * o
                let py = y + cos(dir) * o
                let lw = w * (1.0 - b)
                guard lw > 0.1 else { return }
                var p = Path()
                p.move(to: CGPoint(x: px + cos(dir) * l * b * 1.4, y: py + sin(dir) * l * b * 1.4))
                p.addLine(to: CGPoint(x: px + cos(dir) * l * (0.2 + a * 1.2), y: py + sin(dir) * l * (0.2 + a * 1.2)))
                g.stroke(p, with: .color(pal.line), style: StrokeStyle(lineWidth: lw, lineCap: .round))
            }
        }
    }

    public func ticks(x: Double, y: Double, n: Int = 3, r: Double = 16, len: Double = 9, dir: Double = -0.9, life: Double = 0.4, fan: Double = 0.42) {
        let rScaled = r * scaleFactor
        let lenScaled = len * scaleFactor
        add(life: life) { g, pal, k, _ in
            let a = SakugaMath.easeOut(SakugaMath.clamp(k / 0.5))
            let b = SakugaMath.easeIn(SakugaMath.clamp((k - 0.4) / 0.6))
            var p = Path()
            for i in 0..<n {
                let an = dir + (Double(i) - Double(n - 1) / 2.0) * fan
                let r0 = rScaled + lenScaled * b * 1.25
                let r1 = rScaled + lenScaled * a * 1.25
                guard r1 - r0 >= 0.6 else { continue }
                let hw = 0.07 + 2.2 / (r1 + 8.0)
                p.move(to: CGPoint(x: x + cos(an) * r0, y: y + sin(an) * r0))
                p.addLine(to: CGPoint(x: x + cos(an - hw) * r1, y: y + sin(an - hw) * r1))
                p.addLine(to: CGPoint(x: x + cos(an + hw) * r1, y: y + sin(an + hw) * r1))
                p.closeSubpath()
            }
            g.fill(p, with: .color(pal.accent))
        }
    }

    public func donut(x: Double, y: Double, r: Double = 20, vx: Double = 30, vy: Double = -50, life: Double = 1.0, tilt: Double = -0.25) {
        let ph = SakugaMath.rnd(SakugaMath.tau)
        let rScaled = r * scaleFactor
        add(life: life) { g, pal, k, t in
            let s = SakugaMath.easeBack(SakugaMath.clamp(t / 0.22)) * (1.0 - SakugaMath.easeIn(SakugaMath.clamp((k - 0.6) / 0.4)))
            guard s >= 0.03 else { return }
            let px = x + vx * self.scaleFactor * SakugaMath.easeOut(k) * life
            let py = y + vy * self.scaleFactor * SakugaMath.easeOut(k) * life
            let hole = 0.42 + 0.22 * k

            var p = Path()
            for (m, bump) in [(1.0, 0.09), (hole, 0.05)] {
                for i in 0...48 {
                    let a = Double(i) / 48.0 * SakugaMath.tau
                    let rr = rScaled * s * m * (1.0 + bump * sin(a * 9.0 + ph + t * 2.0))
                    let ex = cos(a) * rr
                    let ey = sin(a) * rr * 0.52
                    let pt = CGPoint(x: px + ex * cos(tilt) - ey * sin(tilt), y: py + ex * sin(tilt) + ey * cos(tilt))
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                p.closeSubpath()
            }

            g.stroke(p, with: .color(pal.line), style: StrokeStyle(lineWidth: 3.0, lineCap: .round, lineJoin: .round))
            g.drawLayer { clipped in
                clipped.clip(to: p, style: FillStyle(eoFill: true))
                clipped.fill(p, with: .color(pal.shade), style: FillStyle(eoFill: true))
                clipped.translateBy(x: rScaled * 0.06, y: -rScaled * 0.2)
                clipped.fill(p, with: .color(pal.fill), style: FillStyle(eoFill: true))
            }
        }
    }

    public func wob(x: Double, y: Double, dir: Double = 1, r: Double = 16, life: Double = 0.45) {
        let rScaled = r * scaleFactor
        add(life: life) { g, pal, k, _ in
            let lw = 2.2 * (1.0 - k)
            guard lw >= 0.2 else { return }
            var p = Path()
            let c: Double = dir > 0 ? 0 : .pi
            for d in [0.0, 7.0 * self.scaleFactor] {
                let rr = rScaled + d + SakugaMath.easeOut(k) * 8.0 * self.scaleFactor
                p.addArc(
                    center: CGPoint(x: x - dir * rScaled, y: y),
                    radius: rr,
                    startAngle: .radians(c - 0.45),
                    endAngle: .radians(c + 0.45),
                    clockwise: false
                )
            }
            g.stroke(p, with: .color(pal.line), style: StrokeStyle(lineWidth: lw, lineCap: .round))
        }
    }

    public func kira(x: Double, y: Double, r: Double = 9, life: Double = 0.6, color: Color? = nil) {
        let rScaled = r * scaleFactor
        add(life: life) { g, pal, k, t in
            let s = rScaled * pow(sin(k * .pi), 0.6)
            guard s > 0.3 else { return }
            let q = s * 0.16
            g.translateBy(x: x, y: y)
            g.rotate(by: .radians(sin(t * 3.0) * 0.2))
            var p = Path()
            p.move(to: CGPoint(x: 0, y: -s))
            p.addQuadCurve(to: CGPoint(x: s * 0.7, y: 0), control: CGPoint(x: q, y: -q))
            p.addQuadCurve(to: CGPoint(x: 0, y: s), control: CGPoint(x: q, y: q))
            p.addQuadCurve(to: CGPoint(x: -s * 0.7, y: 0), control: CGPoint(x: -q, y: q))
            p.addQuadCurve(to: CGPoint(x: 0, y: -s), control: CGPoint(x: -q, y: -q))
            p.closeSubpath()
            g.fill(p, with: .color(color ?? pal.fill))
            g.stroke(p, with: .color(pal.accent), style: StrokeStyle(lineWidth: 2.0, lineJoin: .round))
        }
    }

    public func sfx(
        _ word: SakugaWord,
        x: Double,
        y: Double,
        size: Double = 64,
        rot: Double = -0.14,
        life: Double = 0.95,
        style: SakugaWordStyle = .solid
    ) {
        let wordShape = SakugaWordShape.shape(for: word)
        let s = SakugaSpring(x: 0.2, k: 520, d: 17)
        s.to = 1.0
        var lastT: Double = 0
        let targetW = size * scaleFactor
        let k0 = targetW / Double(wordShape.width)
        let outlineWidth = Double(wordShape.width) * 0.035

        add(life: life) { g, pal, k, t in
            let stepDt = min(max(0, t - lastT), 1.0 / 20.0)
            let sc = s.step(dt: stepDt) * (1.0 - SakugaMath.easeIn(SakugaMath.clamp((k - 0.86) / 0.14))) * k0
            lastT = t
            guard sc > 0.002 else { return }

            g.translateBy(x: x + sin(t * 31.0) * 0.8, y: y + cos(t * 27.0) * 0.8)
            g.rotate(by: .radians(rot + sin(t * 6.0) * 0.03))
            g.scaleBy(x: sc, y: sc)
            g.translateBy(x: -Double(wordShape.width) / 2.0, y: -Double(wordShape.height) / 2.0)

            let edgeColor: Color = (style == .solid) ? pal.sfxEdge : pal.ink
            let fillColor: Color
            switch style {
            case .solid: fillColor = pal.sfxFill
            case .hollow: fillColor = pal.fill
            case .dotted: fillColor = pal.accent
            }

            g.stroke(wordShape.path, with: .color(edgeColor), style: StrokeStyle(lineWidth: outlineWidth * 2.0, lineJoin: .round))
            g.fill(wordShape.path, with: .color(edgeColor))
            g.fill(wordShape.path, with: .color(fillColor))
        }
    }

    // MARK: - VPNGuard Drama Tiers

    /// Tier 1: High Impact (VPN Connect/Disconnect, Kill-Switch, Diagnostics Pass, Update Apply).
    public func triggerHighImpact(rect: CGRect, word: SakugaWord = .don) {
        guard !isCalm else { return }
        let c = safePoint(CGPoint(x: rect.midX, y: rect.midY), margin: isPopover ? 44 : 36)
        let cx = Double(c.x)
        let cy = Double(c.y)
        let hw = Double(rect.width) / 2.0

        burst(x: cx, y: cy, r: isPopover ? 48 : 92, spikes: 17, life: 0.48)
        shards(x: cx, y: cy, n: 10, speed: isPopover ? 190 : 240, size: 8, life: 0.9, arc: SakugaMath.tau, grav: 300)

        for (dx, dy) in [(-1.0, -0.5), (1.0, -1.0), (-1.0, 0.9), (1.0, 1.0)] {
            puff(
                x: clampX(cx + dx * (hw * scaleFactor + 6), padding: 24),
                y: cy + dy * 22 * scaleFactor,
                n: 5,
                size: SakugaMath.rnd(10, 14),
                vx: dx * (isPopover ? 28 : 42),
                vy: dy * 26 - 6,
                life: SakugaMath.rnd(0.7, 1.0)
            )
        }

        let wordY = isPopover ? clampY(cy - 26, padding: 26) : (cy - 68)
        sfx(word, x: clampX(cx + 8, padding: 52), y: wordY, size: isPopover ? 105 : 164, rot: -0.12, life: 1.0)
        ticks(x: clampX(cx - 76 * scaleFactor), y: clampY(cy - 52 * scaleFactor), n: 2, r: 4, len: 20, dir: -2.4, life: 0.45)
        ticks(x: clampX(cx + 86 * scaleFactor), y: clampY(cy - 46 * scaleFactor), n: 2, r: 4, len: 20, dir: -0.7, life: 0.45)

        later(ms: 200) { [weak self] in
            guard let self else { return }
            self.wob(x: self.clampX(cx - hw * self.scaleFactor - 8), y: cy, dir: -1)
            self.wob(x: self.clampX(cx + hw * self.scaleFactor + 8), y: cy, dir: 1)
            self.donut(x: self.clampX(cx + 6, padding: 28), y: self.clampY(cy - 36 * self.scaleFactor, padding: 24), r: 26, vx: 20, vy: -46, life: 1.15)
            self.later(ms: 90) { [weak self] in
                guard let self else { return }
                self.donut(x: self.clampX(cx + 44 * self.scaleFactor, padding: 28), y: self.clampY(cy - 42 * self.scaleFactor, padding: 24), r: 16, vx: 30, vy: -34, life: 1.0)
            }
        }
    }

    public func triggerButtonPress(rect: CGRect) {
        guard !isCalm else { return }
        let c = safePoint(CGPoint(x: rect.midX, y: rect.midY))
        let cx = Double(c.x)
        let cy = Double(c.y)
        let hw = Double(rect.width) / 2.0
        let hh = Double(rect.height) / 2.0
        ticks(x: cx, y: cy - hh - 6, n: 3, r: 4, len: 13, dir: -.pi / 2, life: 0.35, fan: 0.5)
        wob(x: cx - hw - 6, y: cy, dir: -1, r: 10, life: 0.3)
        wob(x: cx + hw + 6, y: cy, dir: 1, r: 10, life: 0.3)
        lines(x: cx, y: cy + hh + 8, n: 3, dir: 0, len: 14, spread: 2, life: 0.25)
    }

    /// Tier 2: Secondary Button / Medium Impact (Server switch, Tab switch, Secondary CTA).
    public func triggerSecondaryClick(rect: CGRect) {
        guard !isCalm else { return }
        let c = safePoint(CGPoint(x: rect.maxX - 8, y: rect.minY - 4))
        ticks(x: c.x, y: c.y, n: 3, r: 5, len: 15, dir: -1.05, life: 0.48, fan: 0.36)
    }

    public func triggerMediumImpact(rect: CGRect, word: SakugaWord? = .kachi) {
        guard !isCalm else { return }
        let c = safePoint(CGPoint(x: rect.midX, y: rect.midY), margin: isPopover ? 42 : 28)
        ticks(x: c.x + Double(rect.width) * 0.35, y: c.y - Double(rect.height) * 0.4, n: 3, r: 6, len: 14, dir: -0.8, life: 0.45, fan: 0.4)
        puff(x: c.x - Double(rect.width) * 0.3, y: c.y, n: 4, size: 8, vx: -18, vy: -12, life: 0.55)
        if let word {
            sfx(word, x: c.x + 14, y: c.y - 36, size: isPopover ? 84 : 108, rot: -0.1, life: 0.72, style: .hollow)
        }
    }

    public func triggerTabLand(rect: CGRect, direction: CGFloat) {
        guard !isCalm else { return }
        let c = safePoint(CGPoint(x: rect.midX, y: rect.midY))
        let cx = Double(c.x)
        let cy = Double(c.y)
        let dir = Double(direction >= 0 ? 1 : -1)
        let hw = Double(rect.width) / 2.0
        let hh = Double(rect.height) / 2.0
        ticks(x: cx, y: cy - hh - 10, n: 3, r: 4, len: 14, dir: -.pi / 2, life: 0.45, fan: 0.5)
        puff(x: cx - dir * (hw + 10), y: cy - 4, n: 4, size: 8, vx: -dir * 20, vy: -12, life: 0.65)
        later(ms: 85) { [weak self] in
            self?.puff(x: cx - dir * (hw + 16), y: cy + 10, n: 3, size: 5.5, vx: -dir * 14, life: 0.5)
        }
        lines(x: cx - dir * hw, y: cy, n: 4, dir: dir > 0 ? .pi : 0, len: 30, spread: 10)
    }

    /// Tier 3 / Checkbox: Full sakuga for prominent checkboxes, light ticks/puff for dense rows.
    public func triggerCheckbox(rect: CGRect, checked: Bool, light: Bool = false) {
        guard !isCalm else { return }
        let c = safePoint(CGPoint(x: rect.midX, y: rect.midY))
        if !checked {
            puff(x: c.x, y: c.y, n: 3, size: light ? 5 : 7, life: 0.38)
            return
        }
        if light {
            ticks(x: c.x + 8, y: c.y - 8, n: 3, r: 4, len: 10, dir: -0.8, life: 0.35, fan: 0.4)
            kira(x: c.x + 12, y: c.y - 10, r: 6, life: 0.45)
        } else {
            slash(x: c.x + 8, y: c.y + 2, len: 120, ang: -0.42, life: 0.48, thick: 11)
            slash(x: c.x - 6, y: c.y + 10, len: 90, ang: 2.72, life: 0.52, thick: 6)
            lines(x: c.x - 28, y: c.y + 20, n: 5, dir: 2.75, len: 50, spread: 12)
            shards(x: c.x, y: c.y, n: 5, speed: 170, size: 5, arc: SakugaMath.tau, grav: 240)
            later(ms: 340) { [weak self] in
                self?.kira(x: c.x + 20, y: c.y - 18, r: 8)
            }
            sfx(.zuza, x: c.x + 24, y: c.y - 46, size: 96, rot: -0.12, style: .dotted)
        }
    }

    public func triggerToastLand(rect: CGRect, isError: Bool) {
        guard !isCalm else { return }
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let cx = Double(c.x)
        let cy = Double(c.y)
        let hw = Double(rect.width) / 2.0
        let hh = Double(rect.height) / 2.0
        lines(x: cx - hw - 4, y: cy, n: 7, dir: .pi, len: 60, spread: 16, life: 0.38)
        for u in [-0.45, -0.32, -0.18] {
            puff(x: cx + Double(rect.width) * u, y: cy + hh + 3, n: 4, size: SakugaMath.rnd(7, 11), vx: -SakugaMath.rnd(10, 26), vy: -8, life: SakugaMath.rnd(0.65, 0.9))
        }
        puff(x: cx + hw + 6, y: cy + 8, n: 3, size: 6.5, vx: 18, life: 0.55)
        shards(x: cx - hw, y: cy + 10, n: 4, size: 4, dir: .pi + 0.5, arc: 1.6)
        ticks(x: cx + 24, y: cy + hh + 10, n: 2, r: 4, len: 14, dir: 0.5)
        sfx(isError ? .don : .zuza, x: cx - 24, y: cy - 44, size: 108, rot: -0.1, style: .dotted)
        wob(x: cx + hw + 6, y: cy, dir: 1)
    }

    public func triggerToastHide(rect: CGRect) {
        guard !isCalm else { return }
        puff(x: rect.midX, y: rect.midY, n: 4, size: 8, life: 0.45)
    }
}
