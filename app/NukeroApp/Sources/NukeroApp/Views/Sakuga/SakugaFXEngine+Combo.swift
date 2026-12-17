import SwiftUI

/// Effects of the sakuga-vfx combo-slash star rating and power-charge hold button
/// (finktheartist/sakuga-vfx `star-rating.js`, `hold-button.js`, MIT — see `SakugaVFXNotice`), ported to the native canvas.
/// Same rules as the rest of the engine: flat tone + shadow tone + ink line, effects leave by
/// shrinking or thinning, never by fading. The 3D cubes and pebbles of the web core are drawn with
/// the engine's 2D crystal shards.
extension SakugaFXEngine {
    private typealias M = SakugaMath

    /// Tilted shockwave ellipse: ink rim around a paper band that thins out.
    func ring(x: Double, y: Double, rx: Double = 40, ry: Double = 12, rot: Double = 0, life: Double = 0.5, w: Double = 5) {
        let rxs = rx * scaleFactor, rys = ry * scaleFactor, ws = w * scaleFactor
        add(life: life) { g, pal, k, _ in
            let s = M.easeOut(k)
            let lw = ws * (1 - M.easeIn(M.clamp((k - 0.25) / 0.75)))
            guard lw >= 0.3 else { return }
            let rect = CGRect(x: -rxs * (0.28 + s), y: -rys * (0.28 + s), width: 2 * rxs * (0.28 + s), height: 2 * rys * (0.28 + s))
            let p = Path(ellipseIn: rect)
                .applying(CGAffineTransform(rotationAngle: rot))
                .applying(CGAffineTransform(translationX: x, y: y))
            g.stroke(p, with: .color(pal.ink), lineWidth: lw + 3.2)
            g.stroke(p, with: .color(pal.fill), lineWidth: lw)
        }
    }

    /// Starburst; `doubleLayer` is the finisher: a lavender outer star with a hot-pink inner one.
    func inkBurst(x: Double, y: Double, r: Double = 138, spikes: Int = 16, life: Double = 0.38, doubleLayer: Bool = false) {
        let rs = r * scaleFactor
        // Explicitly typed steps: the inline tuple literals took the CI compiler (macOS 15)
        // past its type-check time limit.
        let count = spikes * 2
        func angle(_ i: Int) -> Double { Double(i) / Double(count) * M.tau }
        let outer: [(a: Double, m: Double)] = (0..<count).map { (i: Int) -> (a: Double, m: Double) in
            let isValley = i % 2 == 1
            let jitter: Double = isValley ? 0 : M.rnd(-0.04, 0.04)
            let m: Double = isValley ? M.rnd(0.42, 0.54) : M.rnd(0.84, 1.18)
            return (a: angle(i) + jitter, m: m)
        }
        let inner: [(a: Double, m: Double)] = (0..<count).map { (i: Int) -> (a: Double, m: Double) in
            let m: Double = i % 2 == 1 ? M.rnd(0.30, 0.40) : M.rnd(0.62, 0.84)
            return (a: angle(i) + 0.14, m: m)
        }
        add(life: life) { g, pal, k, t in
            let sc = M.easeBack(M.clamp(t / 0.07)) * (1 - M.easeIn(M.clamp((k - 0.52) / 0.48)))
            guard sc >= 0.08 else { return }
            func star(_ pts: [(a: Double, m: Double)], squash: Double) -> Path {
                var p = Path()
                for (i, q) in pts.enumerated() {
                    let pt = CGPoint(x: x + cos(q.a) * rs * q.m * sc, y: y + sin(q.a) * rs * q.m * squash * sc)
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                p.closeSubpath()
                return p
            }
            if doubleLayer {
                g.fill(star(outer, squash: 0.92), with: .color(pal.shade))
                g.fill(star(inner, squash: 0.88), with: .color(pal.accent))
            } else {
                let p = star(outer, squash: 0.82)
                g.fill(p, with: .color(pal.shade))
                g.stroke(p, with: .color(pal.ink), style: StrokeStyle(lineWidth: 2.6 * min(1, sc + 0.2), lineJoin: .miter))
            }
        }
    }

    /// Ink rays around an ellipse that pull inward (the charge "suction").
    func suctionLines(x: Double, y: Double, rx: Double = 86, ry: Double = 32, n: Int = 16, len: Double = 44, life: Double = 0.22) {
        let sc = scaleFactor
        let rays = (0..<n).map { i in
            (a: Double(i) / Double(n) * M.tau + M.rnd(-0.07, 0.07), l: len * M.rnd(0.74, 1.24) * sc, w: M.rnd(1.4, 2.3))
        }
        add(life: life) { g, pal, k, _ in
            let pull = M.easeOut(k)
            let thin = 1 - M.easeIn(M.clamp((k - 0.55) / 0.45))
            guard thin >= 0.08 else { return }
            for r in rays {
                let ca = cos(r.a), sa = sin(r.a)
                let bx = x + ca * (rx + 10 * sc), by = y + sa * (ry + 10 * sc)
                let shift = (1 - pull) * 26 * sc
                let far = shift + r.l * (1 - 0.25 * pull)
                var p = Path()
                p.move(to: CGPoint(x: bx + ca * far, y: by + sa * far))
                p.addLine(to: CGPoint(x: bx + ca * shift, y: by + sa * shift))
                g.stroke(p, with: .color(pal.ink), style: StrokeStyle(lineWidth: r.w * thin, lineCap: .round))
            }
        }
    }

    /// Z-shaped katana ribbon across a control with faceted crystal splinters around it.
    func zSlash(x: Double, y: Double, w: Double = 196, h: Double = 54, life: Double = 0.24) {
        let sc = scaleFactor
        let hw = w * 0.52, hh = h * 0.88
        let pts: [(Double, Double)] = [
            (x - hw * 1.10, y - hh * 0.42), (x + hw * 1.06, y - hh * 1.28),
            (x - hw * 1.02, y + hh * 1.26), (x + hw * 1.14, y + hh * 0.36),
        ]
        let crystals: [(ox: Double, oy: Double, len: Double, wid: Double, rot: Double)] = [
            (-hw * 0.82, -hh * 1.05, 24, 9.5, -0.72), (-hw * 0.24, -hh * 0.82, 18, 7.5, -0.28),
            (hw * 0.96, -hh * 0.88, 26, 10.5, 0.65), (-hw * 0.92, hh * 0.84, 18, 7.5, -1.15),
            (hw * 0.28, hh * 1.05, 20, 8.0, 0.12), (hw * 0.84, hh * 0.92, 24, 9.5, 0.88),
        ]
        add(life: life) { g, pal, k, t in
            let s = M.easeBack(M.clamp(t / 0.05)) * (1 - M.easeIn(M.clamp((k - 0.52) / 0.48)))
            guard s >= 0.08 else { return }
            func zPoly(_ half: Double) -> Path {
                let (p0, p1, p2, p3) = (pts[0], pts[1], pts[2], pts[3])
                var p = Path()
                p.move(to: CGPoint(x: p0.0, y: p0.1))
                p.addLine(to: CGPoint(x: p1.0 + half * 1.4, y: p1.1 - half * 0.9))
                p.addLine(to: CGPoint(x: p2.0 + half * 1.6, y: p2.1 - half * 0.5))
                p.addLine(to: CGPoint(x: p3.0, y: p3.1))
                p.addLine(to: CGPoint(x: p2.0 - half * 1.4, y: p2.1 + half * 0.9))
                p.addLine(to: CGPoint(x: p1.0 - half * 1.6, y: p1.1 + half * 0.5))
                p.closeSubpath()
                return p
            }
            let outer = zPoly(8.2 * sc * s)
            g.stroke(outer, with: .color(pal.ink), style: StrokeStyle(lineWidth: 2.8 * s, lineJoin: .miter))
            g.fill(outer, with: .color(pal.accent))
            g.fill(zPoly(3.4 * sc * s), with: .color(pal.fill))

            let drift = 0.84 + 0.28 * M.easeOut(k)
            for cr in crystals {
                let L = cr.len * sc * s, W = cr.wid * sc * s
                var c = g
                c.translateBy(x: x + cr.ox * drift, y: y + cr.oy * drift)
                c.rotate(by: .radians(cr.rot))
                var whole = Path()
                whole.move(to: CGPoint(x: 0, y: -L)); whole.addLine(to: CGPoint(x: W, y: -L * 0.1))
                whole.addLine(to: CGPoint(x: 0, y: L)); whole.addLine(to: CGPoint(x: -W, y: -L * 0.1))
                whole.closeSubpath()
                var facet = Path()
                facet.move(to: CGPoint(x: 0, y: -L)); facet.addLine(to: CGPoint(x: W, y: -L * 0.1))
                facet.addLine(to: CGPoint(x: 0, y: L)); facet.closeSubpath()
                c.fill(whole, with: .color(pal.fill))
                c.fill(facet, with: .color(pal.shade))
                c.stroke(whole, with: .color(pal.ink), style: StrokeStyle(lineWidth: 2.0 * s, lineJoin: .round))
            }
        }
    }

    /// Four-point cross-nova gleam with two pink mini-stars.
    func starNova(x: Double, y: Double, r: Double = 84, life: Double = 0.34) {
        let sc = scaleFactor
        let minis: [(ox: Double, oy: Double, r: Double)] = [(-36, -54, 9.5), (-98, 52, 10.5)]
        add(life: life) { g, pal, k, t in
            let s = M.easeBack(M.clamp(t / 0.06)) * (1 - M.easeIn(M.clamp((k - 0.54) / 0.46)))
            guard s >= 0.08 else { return }
            let R = r * sc * s
            func cross(_ v: Double, _ h: Double, _ d: Double, _ w: Double) -> Path {
                let sp: [(Double, Double)] = [
                    (0, -v), (w, -w), (d, -d), (w * 1.15, -w * 0.45), (h, 0), (w * 1.15, w * 0.45),
                    (d, d), (w, w), (0, v), (-w, w), (-d, d), (-w * 1.15, w * 0.45),
                    (-h, 0), (-w * 1.15, -w * 0.45), (-d, -d), (-w, -w),
                ]
                var p = Path()
                for (i, q) in sp.enumerated() {
                    let pt = CGPoint(x: x + q.0, y: y + q.1)
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                p.closeSubpath()
                return p
            }
            let big = cross(R * 1.12, R * 0.90, R * 0.46, R * 0.16)
            g.stroke(big, with: .color(pal.ink), style: StrokeStyle(lineWidth: 3.0 * s, lineJoin: .miter))
            g.fill(big, with: .color(pal.accent))
            g.fill(cross(R * 0.68, R * 0.54, R * 0.24, R * 0.09), with: .color(pal.fill))

            let drift = 0.88 + 0.24 * M.easeOut(k)
            for ms in minis {
                let mx = x + ms.ox * sc * drift, my = y + ms.oy * sc * drift, mr = ms.r * sc * s
                var p = Path()
                for i in 0..<10 {
                    let a = -Double.pi / 2 + Double(i) / 10 * M.tau
                    let rr = i % 2 == 1 ? mr * 0.44 : mr
                    let pt = CGPoint(x: mx + cos(a) * rr, y: my + sin(a) * rr)
                    if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
                }
                p.closeSubpath()
                g.fill(p, with: .color(pal.accent))
                g.stroke(p, with: .color(pal.ink), lineWidth: 2.0 * s)
            }
        }
    }

    /// Billowing smoke column thrown outward from a shockwave rim at angle `ang`.
    func smokePlume(x: Double, y: Double, ang: Double = -0.76, startR: Double = 62, len: Double = 136, headR: Double = 34, life: Double = 0.78) {
        let sR = startR * scaleFactor, ln = len * scaleFactor, hR = headR * scaleFactor
        let seed = M.rnd(M.tau)
        let lobes: [(u: Double, v: Double, r: Double)] = [
            (0, 0, 0.96), (0.54, -0.46, 0.76), (0.48, 0.52, 0.66), (-0.36, -0.48, 0.58),
            (-0.42, 0.44, 0.62), (0.90, -0.06, 0.50), (0.76, 0.34, 0.44),
        ]
        add(life: life) { [self] g, pal, k, t in
            let enter = M.easeOut(M.clamp(k / 0.28))
            let exit = M.easeIn(M.clamp((k - 0.52) / 0.48))
            let s = M.easeBack(M.clamp(t / 0.12)) * (1 - exit)
            guard s >= 0.08 else { return }
            let L = sR + (ln - sR) * (0.34 + 0.74 * enter)
            let R = hR * (0.48 + 0.60 * enter) * (1 - exit * 0.85)
            let stalk = 1 - M.easeIn(M.clamp((k - 0.14) / 0.34))
            let ca = cos(ang), sa = sin(ang), nx = -sa, ny = ca
            let hx = x + ca * L, hy = y + sa * L
            var circles: [(x: Double, y: Double, r: Double)] = lobes.map { lb in
                (x: hx + ca * lb.u * R * 0.74 + nx * lb.v * R * 0.74,
                 y: hy + sa * lb.u * R * 0.74 + ny * lb.v * R * 0.74,
                 r: R * lb.r * (1 + 0.06 * sin(t * 7 + lb.u * 4 + seed)))
            }
            if stalk > 0.08 {
                for i in 0..<3 {
                    let f = (Double(i) + 0.35) / 3
                    let d = M.lerp(sR * (1 + (1 - stalk) * 0.45), L - R * 0.4, f)
                    let rr = R * M.lerp(0.24, 0.54, f) * stalk
                    let wob = sin(f * 5 + seed) * R * 0.16
                    if rr > 2 { circles.append((x: x + ca * d + nx * wob, y: y + sa * d + ny * wob, r: rr)) }
                }
            }
            self.drawBlob(in: &g, pal: pal, circles: circles, lineWidth: 2.1 * min(1, s + 0.2), lx: -1.2, arcs: true, deep: 1.2)
        }
    }

    /// Small rock pulled toward the control while it charges.
    func pebble(x: Double, y: Double, size: Double = 7.5, vy: Double = -44, drift: Double = 10, life: Double = 0.85) {
        let s0 = size * scaleFactor
        let vx = M.rnd(-drift, drift)
        let spin = M.rnd(-2.6, 2.6)
        let pts = (0..<6).map { i -> CGPoint in
            let a = Double(i) / 6 * M.tau + M.rnd(-0.25, 0.25)
            let rr = M.rnd(0.78, 1.12)
            return CGPoint(x: cos(a) * rr, y: sin(a) * rr * 0.86)
        }
        add(life: life) { [self] g, pal, k, t in
            let sc = M.easeBack(M.clamp(t / 0.16)) * (1 - M.easeIn(M.clamp((k - 0.64) / 0.36)))
            guard sc >= 0.12 else { return }
            g.translateBy(x: x + vx * t, y: y + vy * M.easeOut(k) * life)
            g.rotate(by: .radians(spin * t))
            var p = Path()
            for (i, q) in pts.enumerated() {
                let pt = CGPoint(x: q.x * s0 * sc, y: q.y * s0 * sc)
                if i == 0 { p.move(to: pt) } else { p.addLine(to: pt) }
            }
            p.closeSubpath()
            self.drawShape(in: &g, pal: pal, path: p, lineWidth: 1.2, offset: s0 * sc * 0.35)
        }
    }

    /// Curved lavender wind swoosh under a control (the star rating's hover charge).
    func swoosh(x: Double, y: Double, w: Double, life: Double = 0.22) {
        let hw = w * 0.56
        add(life: life) { g, pal, k, _ in
            let head = M.easeOut(M.clamp(k / 0.34)), tail = M.easeIn(M.clamp((k - 0.30) / 0.70))
            guard head - tail >= 0.04 else { return }
            var p = Path()
            p.move(to: CGPoint(x: x - hw * 1.05, y: y + 4))
            p.addCurve(to: CGPoint(x: x + hw * 1.06, y: y + 2),
                       control1: CGPoint(x: x - hw * 0.92, y: y + 52), control2: CGPoint(x: x + hw * 0.45, y: y + 54))
            p.addCurve(to: CGPoint(x: x - hw * 1.05, y: y + 4),
                       control1: CGPoint(x: x + hw * 0.35, y: y + 38), control2: CGPoint(x: x - hw * 0.72, y: y + 36))
            p.closeSubpath()
            g.fill(p, with: .color(pal.shade))
            var edge = Path()
            edge.move(to: CGPoint(x: x - hw * 0.25, y: y + 44))
            edge.addQuadCurve(to: CGPoint(x: x + hw * 0.94, y: y + 16), control: CGPoint(x: x + hw * 0.48, y: y + 42))
            g.stroke(edge, with: .color(pal.ink), lineWidth: 2.0 * (1 - tail * 0.8))
        }
    }
}
