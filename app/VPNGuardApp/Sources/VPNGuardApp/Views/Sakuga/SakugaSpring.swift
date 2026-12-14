import Foundation
import CoreGraphics

/// Spring physics and easing curves of VPNGuard's own Sakuga design system.
/// Native Swift, no external runtime or package: tune and extend freely.
public final class SakugaSpring {
    public var x: Double
    public var v: Double = 0
    public var to: Double
    public var k: Double
    public var d: Double

    public init(x: Double = 0, k: Double = 300, d: Double = 20) {
        self.x = x
        self.to = x
        self.k = k
        self.d = d
    }

    @discardableResult
    public func step(dt: Double) -> Double {
        guard dt > 0 else { return x }
        let safeDt = min(dt, 1.0 / 20.0)
        let steps = max(1, Int(ceil(safeDt / 0.008)))
        let h = safeDt / Double(steps)
        for _ in 0..<steps {
            v += (-k * (x - to) - d * v) * h
            x += v * h
        }
        return x
    }

    public var isSettled: Bool {
        abs(x - to) < 0.001 && abs(v) < 0.01
    }
}

public enum SakugaMath {
    public static let tau = Double.pi * 2.0

    @inline(__always)
    public static func clamp(_ v: Double, _ a: Double = 0, _ b: Double = 1) -> Double {
        min(b, max(a, v))
    }

    @inline(__always)
    public static func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double {
        a + (b - a) * t
    }

    @inline(__always)
    public static func rnd(_ a: Double = 1, _ b: Double? = nil) -> Double {
        if let b {
            return Double.random(in: min(a, b)...max(a, b))
        }
        return Double.random(in: 0...max(0.0001, a))
    }

    /// Cubic ease-out
    @inline(__always)
    public static func easeOut(_ t: Double) -> Double {
        let u = 1.0 - t
        return 1.0 - u * u * u
    }

    /// Cubic ease-in
    @inline(__always)
    public static func easeIn(_ t: Double) -> Double {
        t * t * t
    }

    /// Overshoot back-out curve
    @inline(__always)
    public static func easeBack(_ t: Double) -> Double {
        let u = t - 1.0
        return 1.0 + 2.70158 * u * u * u + 1.70158 * u * u
    }
}
