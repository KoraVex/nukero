import AppKit
import CoreGraphics
import SwiftUI

/// Renders the 18×18 pt Kiri-Shield menu bar icon in Nukero's Paper & Ink / Sakuga VFX style.
///
/// The geometry features a sharp heraldic shield with a longitudinal central facet,
/// sliced diagonally from bottom-left to top-right with negative space, a slight
/// shear offset between the upper and lower halves, and short blade-exit overhangs.
public enum MenuBarShieldIcon {
    public static let iconSize = NSSize(width: 18, height: 18)

    public enum State: Equatable, Hashable, Sendable {
        case disconnected
        case connected
        case connecting(frame: Int = 0)
        case error

        /// Normalized 3-frame sakuga step index (0, 1, 2) for connecting transitions.
        public var clampedConnectingFrame: Int {
            guard case .connecting(let frame) = self else { return 0 }
            return min(max(frame, 0), 2)
        }
    }

    // MARK: - Palette (sRGB)

    /// Emerald green `#10A35A` for active protection.
    static let connectedColor = NSColor(srgbRed: 0.063, green: 0.639, blue: 0.353, alpha: 1.0)

    /// Signal dark red `#C92A2A` for errors, daemon failures, or kill-switch lockouts.
    static let errorColor = NSColor(srgbRed: 0.788, green: 0.165, blue: 0.165, alpha: 1.0)

    // MARK: - Public Renderer & Cache

    private static let cacheLock = NSLock()
    private static var renderedCache: [State: NSImage] = [:]

    private static func normalizedState(_ state: State) -> State {
        switch state {
        case .connecting:
            return .connecting(frame: state.clampedConnectingFrame)
        case .disconnected, .connected, .error:
            return state
        }
    }

    /// Returns a cached 18×18 pt Retina-capable `NSImage` for the given Kiri-Shield state.
    public static func render(state: State) -> NSImage {
        let key = normalizedState(state)
        cacheLock.lock()
        if let cached = renderedCache[key] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let image = NSImage(size: iconSize, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else {
                return false
            }
            draw(state: key, in: ctx)
            return true
        }
        image.size = iconSize
        image.isTemplate = isTemplate(for: key)

        cacheLock.lock()
        if let existing = renderedCache[key] {
            cacheLock.unlock()
            return existing
        }
        renderedCache[key] = image
        cacheLock.unlock()
        return image
    }

    /// Maps the live view model state to the corresponding `MenuBarShieldIcon.State`.
    @MainActor
    public static func state(for vm: NukeroViewModel, connectingFrame: Int = 0) -> State {
        if vm.presentation == .checking {
            return .connecting(frame: min(max(connectingFrame, 0), 2))
        }
        if vm.isTunnelRecovering || vm.presentation == .unknown {
            return .error
        }
        if vm.isProtectionActive {
            return .connected
        }
        return .disconnected
    }

    static func isTemplate(for state: State) -> Bool {
        switch state {
        case .disconnected, .connecting:
            return true
        case .connected, .error:
            return false
        }
    }

    // MARK: - Geometry & Sakuga Frame Parameters

    private struct CutMetrics {
        let halfGap: CGFloat
        let shearOffset: CGPoint
        let overhangLength: CGFloat
    }

    private static func metrics(for state: State) -> CutMetrics {
        switch state {
        case .disconnected:
            return CutMetrics(
                halfGap: 0.85,
                shearOffset: CGPoint(x: 0.36, y: -0.22),
                overhangLength: 1.35
            )
        case .connected:
            return CutMetrics(
                halfGap: 0.78,
                shearOffset: CGPoint(x: 0.32, y: -0.20),
                overhangLength: 1.35
            )
        case .error:
            return CutMetrics(
                halfGap: 0.90,
                shearOffset: CGPoint(x: 0.42, y: -0.26),
                overhangLength: 1.45
            )
        case .connecting(let frame):
            // 3-frame stepped sakuga closure: wide slash -> mid snap -> locked impact
            switch min(max(frame, 0), 2) {
            case 0:
                return CutMetrics(
                    halfGap: 1.45,
                    shearOffset: CGPoint(x: 0.72, y: -0.44),
                    overhangLength: 1.65
                )
            case 1:
                return CutMetrics(
                    halfGap: 1.05,
                    shearOffset: CGPoint(x: 0.48, y: -0.30),
                    overhangLength: 1.45
                )
            default:
                return CutMetrics(
                    halfGap: 0.72,
                    shearOffset: CGPoint(x: 0.24, y: -0.15),
                    overhangLength: 1.25
                )
            }
        }
    }

    // Sharp heraldic shield contour centered in 18x18 non-flipped coordinates.
    // Bounds: x in [3.2, 14.8], y in [2.1, 15.9] — leaves ~2 pt margin for overhang & stroke.
    private static let shieldVertices: [CGPoint] = [
        CGPoint(x: 9.0, y: 15.9),   // Top center crest
        CGPoint(x: 14.8, y: 14.1),  // Top-right shoulder
        CGPoint(x: 14.1, y: 8.1),   // Mid-right waist
        CGPoint(x: 9.0, y: 2.1),    // Bottom heraldic point
        CGPoint(x: 3.9, y: 8.1),    // Mid-left waist
        CGPoint(x: 3.2, y: 14.1)    // Top-left shoulder
    ]

    // Inner bevel contour for crisp volume at 18x18 pt.
    private static let innerBevelVertices: [CGPoint] = [
        CGPoint(x: 9.0, y: 14.4),
        CGPoint(x: 13.3, y: 13.0),
        CGPoint(x: 12.8, y: 8.3),
        CGPoint(x: 9.0, y: 3.8),
        CGPoint(x: 5.2, y: 8.3),
        CGPoint(x: 4.7, y: 13.0)
    ]

    // Diagonal blade cut line passing through (9.0, 9.0) from bottom-left to top-right.
    private static let cutOrigin = CGPoint(x: 9.0, y: 9.0)
    private static let cutDirection = normalized(CGPoint(x: 12.0, y: 11.2)) // ~43 deg
    private static let cutNormal = CGPoint(x: -cutDirection.y, y: cutDirection.x)

    // MARK: - CoreGraphics Drawing

    private static func draw(state: State, in ctx: CGContext) {
        ctx.saveGState()
        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setLineJoin(.miter)
        ctx.setLineCap(.square)
        ctx.setMiterLimit(4.0)

        let m = metrics(for: state)
        let upperOffset = CGPoint(x: -m.shearOffset.x, y: -m.shearOffset.y)
        let lowerOffset = m.shearOffset

        // Clip shield into upper-left and lower-right polygons separated by 2 * halfGap.
        let upperShield = clipPolygon(shieldVertices, keepPositiveSide: true, offset: m.halfGap)
        let lowerShield = clipPolygon(shieldVertices, keepPositiveSide: false, offset: m.halfGap)

        switch state {
        case .disconnected, .connecting:
            let inkColor = NSColor.labelColor.cgColor
            ctx.setStrokeColor(inkColor)

            drawOutlineHalf(
                outerPoly: upperShield,
                innerBevel: clipPolygon(innerBevelVertices, keepPositiveSide: true, offset: m.halfGap),
                ridgeTop: CGPoint(x: 9.0, y: 15.6),
                ridgeBottom: CGPoint(x: 9.0, y: 2.4),
                keepPositiveSide: true,
                halfGap: m.halfGap,
                translation: upperOffset,
                in: ctx
            )
            drawOutlineHalf(
                outerPoly: lowerShield,
                innerBevel: clipPolygon(innerBevelVertices, keepPositiveSide: false, offset: m.halfGap),
                ridgeTop: CGPoint(x: 9.0, y: 15.6),
                ridgeBottom: CGPoint(x: 9.0, y: 2.4),
                keepPositiveSide: false,
                halfGap: m.halfGap,
                translation: lowerOffset,
                in: ctx
            )

            drawSlashOverhangs(
                color: inkColor,
                lineWidth: 1.15,
                overhangLength: m.overhangLength,
                in: ctx
            )

        case .connected:
            let fillColor = connectedColor.cgColor
            drawFilledHalf(
                outerPoly: upperShield,
                innerBevel: clipPolygon(innerBevelVertices, keepPositiveSide: true, offset: m.halfGap),
                fillColor: fillColor,
                translation: upperOffset,
                isUpper: true,
                in: ctx
            )
            drawFilledHalf(
                outerPoly: lowerShield,
                innerBevel: clipPolygon(innerBevelVertices, keepPositiveSide: false, offset: m.halfGap),
                fillColor: fillColor,
                translation: lowerOffset,
                isUpper: false,
                in: ctx
            )
            drawSlashOverhangs(
                color: fillColor,
                lineWidth: 1.15,
                overhangLength: m.overhangLength,
                in: ctx
            )

        case .error:
            let fillColor = errorColor.cgColor
            drawFilledHalf(
                outerPoly: upperShield,
                innerBevel: clipPolygon(innerBevelVertices, keepPositiveSide: true, offset: m.halfGap),
                fillColor: fillColor,
                translation: upperOffset,
                isUpper: true,
                in: ctx
            )
            drawFilledHalf(
                outerPoly: lowerShield,
                innerBevel: clipPolygon(innerBevelVertices, keepPositiveSide: false, offset: m.halfGap),
                fillColor: fillColor,
                translation: lowerOffset,
                isUpper: false,
                in: ctx
            )
            drawSlashOverhangs(
                color: fillColor,
                lineWidth: 1.2,
                overhangLength: m.overhangLength,
                in: ctx
            )
        }

        ctx.restoreGState()
    }

    private static func drawOutlineHalf(
        outerPoly: [CGPoint],
        innerBevel: [CGPoint],
        ridgeTop: CGPoint,
        ridgeBottom: CGPoint,
        keepPositiveSide: Bool,
        halfGap: CGFloat,
        translation: CGPoint,
        in ctx: CGContext
    ) {
        guard outerPoly.count >= 3 else { return }

        ctx.saveGState()
        ctx.translateBy(x: translation.x, y: translation.y)

        // Outer shield contour
        ctx.setLineWidth(1.2)
        ctx.beginPath()
        addPolygon(outerPoly, to: ctx)
        ctx.strokePath()

        // Inner bevel facet (subtle crisp line)
        if innerBevel.count >= 3 {
            ctx.saveGState()
            ctx.setAlpha(0.55)
            ctx.setLineWidth(0.8)
            ctx.beginPath()
            addPolygon(innerBevel, to: ctx)
            ctx.strokePath()
            ctx.restoreGState()
        }

        // Longitudinal central ridge clipped to the half-plane
        if let clippedRidge = clipSegment(from: ridgeTop, to: ridgeBottom, keepPositiveSide: keepPositiveSide, offset: halfGap) {
            ctx.setLineWidth(0.95)
            ctx.beginPath()
            ctx.move(to: clippedRidge.0)
            ctx.addLine(to: clippedRidge.1)
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    private static func drawFilledHalf(
        outerPoly: [CGPoint],
        innerBevel: [CGPoint],
        fillColor: CGColor,
        translation: CGPoint,
        isUpper: Bool,
        in ctx: CGContext
    ) {
        guard outerPoly.count >= 3 else { return }

        ctx.saveGState()
        ctx.translateBy(x: translation.x, y: translation.y)

        // Solid shield half
        ctx.setFillColor(fillColor)
        ctx.beginPath()
        addPolygon(outerPoly, to: ctx)
        ctx.fillPath()

        // Clip interior details to the filled half so nothing bleeds into the negative-space cut
        ctx.beginPath()
        addPolygon(outerPoly, to: ctx)
        ctx.clip()

        // Left-side facet tonal lift for Paper & Ink 3D ridge
        let leftFacet: [CGPoint] = [
            CGPoint(x: 9.0, y: 15.9),
            CGPoint(x: 9.0, y: 2.1),
            CGPoint(x: 3.9, y: 8.1),
            CGPoint(x: 3.2, y: 14.1)
        ]
        ctx.setFillColor(NSColor.white.withAlphaComponent(isUpper ? 0.16 : 0.10).cgColor)
        ctx.beginPath()
        addPolygon(leftFacet, to: ctx)
        ctx.fillPath()

        // Crisp central longitudinal ridge & inner bevel highlight
        ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.32).cgColor)
        ctx.setLineWidth(0.75)
        ctx.beginPath()
        ctx.move(to: CGPoint(x: 9.0, y: 15.6))
        ctx.addLine(to: CGPoint(x: 9.0, y: 2.4))
        ctx.strokePath()

        if innerBevel.count >= 3 {
            ctx.setStrokeColor(NSColor.white.withAlphaComponent(0.22).cgColor)
            ctx.setLineWidth(0.65)
            ctx.beginPath()
            addPolygon(innerBevel, to: ctx)
            ctx.strokePath()
        }

        ctx.restoreGState()
    }

    private static func drawSlashOverhangs(
        color: CGColor,
        lineWidth: CGFloat,
        overhangLength: CGFloat,
        in ctx: CGContext
    ) {
        // Compute intersection range of the cut line with the shield bounds along cutDirection,
        // then draw crisp short blade-entry and blade-exit ticks just outside the silhouette.
        let entryBase = CGPoint(
            x: cutOrigin.x - cutDirection.x * 5.7,
            y: cutOrigin.y - cutDirection.y * 5.7
        )
        let entryTip = CGPoint(
            x: entryBase.x - cutDirection.x * overhangLength,
            y: entryBase.y - cutDirection.y * overhangLength
        )

        let exitBase = CGPoint(
            x: cutOrigin.x + cutDirection.x * 5.7,
            y: cutOrigin.y + cutDirection.y * 5.7
        )
        let exitTip = CGPoint(
            x: exitBase.x + cutDirection.x * overhangLength,
            y: exitBase.y + cutDirection.y * overhangLength
        )

        ctx.saveGState()
        ctx.setStrokeColor(color)
        ctx.setLineWidth(lineWidth)
        ctx.setLineCap(.square)

        ctx.beginPath()
        ctx.move(to: entryBase)
        ctx.addLine(to: entryTip)
        ctx.move(to: exitBase)
        ctx.addLine(to: exitTip)
        ctx.strokePath()

        ctx.restoreGState()
    }

    // MARK: - Half-Plane Clipping Helpers

    private static func signedDistance(_ p: CGPoint) -> CGFloat {
        let dx = p.x - cutOrigin.x
        let dy = p.y - cutOrigin.y
        return dx * cutNormal.x + dy * cutNormal.y
    }

    private static func clipPolygon(_ polygon: [CGPoint], keepPositiveSide: Bool, offset: CGFloat) -> [CGPoint] {
        guard polygon.count >= 3 else { return [] }

        func isInside(_ p: CGPoint) -> Bool {
            let d = signedDistance(p)
            return keepPositiveSide ? (d >= offset) : (d <= -offset)
        }

        func intersection(_ a: CGPoint, _ b: CGPoint) -> CGPoint {
            let da = signedDistance(a) - (keepPositiveSide ? offset : -offset)
            let db = signedDistance(b) - (keepPositiveSide ? offset : -offset)
            let denom = da - db
            guard abs(denom) > 1e-6 else { return a }
            let t = da / denom
            return CGPoint(
                x: a.x + (b.x - a.x) * t,
                y: a.y + (b.y - a.y) * t
            )
        }

        var output: [CGPoint] = []
        var prev = polygon[polygon.count - 1]
        var prevInside = isInside(prev)

        for curr in polygon {
            let currInside = isInside(curr)
            if currInside {
                if !prevInside {
                    output.append(intersection(prev, curr))
                }
                output.append(curr)
            } else if prevInside {
                output.append(intersection(prev, curr))
            }
            prev = curr
            prevInside = currInside
        }

        return output
    }

    private static func clipSegment(
        from a: CGPoint,
        to b: CGPoint,
        keepPositiveSide: Bool,
        offset: CGFloat
    ) -> (CGPoint, CGPoint)? {
        let threshold = keepPositiveSide ? offset : -offset
        let da = signedDistance(a) - threshold
        let db = signedDistance(b) - threshold
        let aInside = keepPositiveSide ? (da >= 0) : (da <= 0)
        let bInside = keepPositiveSide ? (db >= 0) : (db <= 0)

        if aInside && bInside { return (a, b) }
        if !aInside && !bInside { return nil }

        let denom = da - db
        guard abs(denom) > 1e-6 else { return nil }
        let t = da / denom
        let inter = CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t)
        return aInside ? (a, inter) : (inter, b)
    }

    private static func addPolygon(_ points: [CGPoint], to ctx: CGContext) {
        guard let first = points.first else { return }
        ctx.move(to: first)
        for p in points.dropFirst() {
            ctx.addLine(to: p)
        }
        ctx.closePath()
    }

    private static func normalized(_ v: CGPoint) -> CGPoint {
        let len = hypot(v.x, v.y)
        guard len > 1e-6 else { return CGPoint(x: 1, y: 0) }
        return CGPoint(x: v.x / len, y: v.y / len)
    }
}

/// SwiftUI menu bar label view that drives the 3-frame stepped sakuga transition
/// during `.connecting` with zero idle timers or background CPU usage.
public struct MenuBarShieldLabel: View {
    @Bindable var vm: NukeroViewModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var connectingFrame: Int = 0

    public init(vm: NukeroViewModel) {
        self.vm = vm
    }

    private var baseState: MenuBarShieldIcon.State {
        MenuBarShieldIcon.state(for: vm, connectingFrame: connectingFrame)
    }

    public var body: some View {
        let icon = MenuBarShieldIcon.render(state: baseState)
        Image(nsImage: icon)
            .renderingMode(icon.isTemplate ? .template : .original)
            .frame(width: 18, height: 18, alignment: .center)
            .accessibilityLabel(vm.presentation.title + ". " + vm.protectionDetail)
            .task(id: vm.protectionState == .turningOn) {
                guard vm.protectionState == .turningOn else {
                    connectingFrame = 0
                    return
                }
                if reduceMotion {
                    connectingFrame = 2
                    return
                }
                connectingFrame = 0
                for step in 1...2 {
                    try? await Task.sleep(nanoseconds: 110_000_000)
                    guard !Task.isCancelled, vm.protectionState == .turningOn else { return }
                    connectingFrame = step
                }
            }
    }
}
