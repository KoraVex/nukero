import XCTest
import Observation
@testable import NukeroApp

extension NukeroAppTests {
    func testVGFormattersAndByteFormatter() {
        XCTAssertEqual(ByteFormatter.formatSpeed(0), "0 Б/с")
        XCTAssertEqual(ByteFormatter.format(512), "512 Б")
        XCTAssertEqual(ByteFormatter.formatSpeed(2048), "2.0 КБ/с")

        XCTAssertEqual(VGFormatters.formatPID(40868), "40868")
        XCTAssertEqual(VGFormatters.formatPID(nil), "—")

        XCTAssertEqual(VGFormatters.formatProtocol("xhttp"), "XHTTP")
        XCTAssertEqual(VGFormatters.formatProtocol("reality"), "Reality")
        XCTAssertEqual(VGFormatters.formatProtocol("tls"), "TLS")

        let ansi = "\u{001B}[32mINFO\u{001B}[0m connected"
        XCTAssertEqual(VGFormatters.stripANSI(ansi), "INFO connected")
    }

    func testStage3FormattersCountdownAndIconCache() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(VGFormatters.formatCountdown(until: base.addingTimeInterval(299), now: base), "04:59")
        XCTAssertEqual(VGFormatters.formatCountdown(until: base.addingTimeInterval(1), now: base), "00:01")
        XCTAssertNil(VGFormatters.formatCountdown(until: base.addingTimeInterval(-1), now: base))

        XCTAssertTrue(AppIconCache.shared.exists("/bin/ls"))
        XCTAssertFalse(AppIconCache.shared.exists("/nonexistent/nukero-missing-binary"))
    }

    func testSakugaSpringWordsAndToggleSprites() {
        let spring = SakugaSpring(x: 0.0, k: 300, d: 20)
        spring.to = 1.0
        for _ in 0..<120 {
            spring.step(dt: 1.0 / 60.0)
        }
        XCTAssertTrue(spring.isSettled)
        XCTAssertEqual(spring.x, 1.0, accuracy: 0.01)

        for word in SakugaWord.allCases {
            let shape = SakugaWordShape.shape(for: word)
            XCTAssertGreaterThan(shape.width, 0)
            XCTAssertGreaterThan(shape.height, 0)
            XCTAssertFalse(shape.path.isEmpty)
        }

        XCTAssertEqual(SakugaToggleSprites.decodeAndDownsampleFrames().count, 43)
    }

    func testSakugaSpringHandlesLargeDtSpikeWithoutHangOrNaN() {
        let spring = SakugaSpring(x: 0.0, k: 300, d: 20)
        spring.to = 1.0

        let start = Date()
        for _ in 0..<100 {
            let value = spring.step(dt: 600.0)
            XCTAssertFalse(value.isNaN)
            XCTAssertFalse(value.isInfinite)
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 0.25)
    }

    func testSakugaThemeWCAGContrastRatios() {
        func relativeLuminance(_ color: NSColor) -> Double {
            let srgb = color.usingColorSpace(.sRGB)!
            func lin(_ c: CGFloat) -> Double {
                let v = Double(c)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * lin(srgb.redComponent)
                + 0.7152 * lin(srgb.greenComponent)
                + 0.0722 * lin(srgb.blueComponent)
        }
        func contrastRatio(_ a: NSColor, _ b: NSColor) -> Double {
            let l1 = relativeLuminance(a)
            let l2 = relativeLuminance(b)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }

        let lightSurfaces = [SakugaTheme.Palette.paperBgLight, SakugaTheme.Palette.cardLight]
        let lightForegrounds = [
            SakugaTheme.Palette.dimLight,
            SakugaTheme.Palette.accentPinkFill,
            VGPrimitives.Palette.emerald700,
            VGPrimitives.Palette.amber700,
            VGPrimitives.Palette.red700
        ]
        for bg in lightSurfaces {
            for fg in lightForegrounds {
                XCTAssertGreaterThanOrEqual(contrastRatio(fg, bg), 4.5)
            }
        }

        let darkCard = SakugaTheme.Palette.cardDark
        let darkForegrounds = [
            SakugaTheme.Palette.dimDark,
            SakugaTheme.Palette.accentPink,
            VGPrimitives.Palette.emerald400,
            VGPrimitives.Palette.amber400,
            VGPrimitives.Palette.red400
        ]
        for fg in darkForegrounds {
            XCTAssertGreaterThanOrEqual(contrastRatio(fg, darkCard), 4.5)
        }
    }

    @MainActor
    func testSakugaFXEnginePopoverSafePointKeepsToggleCentered() {
        let engine = SakugaFXEngine(isPopover: true)
        engine.updateStageSize(CGSize(width: VGComponentTokens.Popover.width, height: 180))

        // SakugaToggle sits at x ≈ 198 inside the 316 pt popover (with gear + ellipsis on its right)
        let toggleCenter = CGPoint(x: 198, y: 42)
        let resolved = engine.safePoint(toggleCenter)
        XCTAssertEqual(resolved.x, toggleCenter.x, accuracy: 0.1)

        // Near right edge, safePoint clamps within [44, 316 - 44]
        let nearEdge = engine.safePoint(CGPoint(x: 308, y: 42))
        XCTAssertLessThanOrEqual(nearEdge.x, VGComponentTokens.Popover.width - 44)
    }

    @MainActor
    func testUpdaterAndSakugaEngineInvalidateOnlyTheirReaders() {
        let updater = GitHubReleaseUpdater.shared
        let savedError = updater.backendInstallError
        defer { updater.backendInstallError = savedError }
        let errorReaderInvalidated = LockedValue<Bool>(false)
        let statusReaderInvalidated = LockedValue<Bool>(false)
        withObservationTracking { _ = updater.backendInstallError } onChange: { errorReaderInvalidated.value = true }
        withObservationTracking { _ = updater.status } onChange: { statusReaderInvalidated.value = true }
        updater.backendInstallError = "test"
        XCTAssertTrue(errorReaderInvalidated.value)
        XCTAssertFalse(statusReaderInvalidated.value)

        // Per-frame engine bookkeeping is @ObservationIgnored: only hasActiveEffects may redraw the canvas.
        let engine = SakugaFXEngine(isPopover: false)
        let canvasInvalidated = LockedValue<Bool>(false)
        withObservationTracking { _ = engine.hasActiveEffects } onChange: { canvasInvalidated.value = true }
        engine.updateStageSize(CGSize(width: 400, height: 300))
        engine.isCalm = true
        XCTAssertFalse(canvasInvalidated.value)
    }

    func testIndeterminateProgressSweepIsSmoothAndOneWay() {
        let period = SakugaProgress.sweepPeriod
        let seg = SakugaProgress.segmentFraction
        let base = 1_000.0 * period
        XCTAssertEqual(SakugaProgress.sweepLeadingEdge(at: base), -seg, accuracy: 1e-9)
        XCTAssertEqual(SakugaProgress.sweepLeadingEdge(at: base + period * 0.999_999), 1.0, accuracy: 1e-4)
        // 120 Hz frames: never moves backwards within a sweep, and no frame jumps more than 3% of the track.
        var previous = SakugaProgress.sweepLeadingEdge(at: base)
        for frame in 1..<Int(period * 120) {
            let x = SakugaProgress.sweepLeadingEdge(at: base + Double(frame) / 120.0)
            XCTAssertGreaterThanOrEqual(x, previous - 1e-12)
            XCTAssertLessThan(x - previous, 0.03)
            previous = x
        }
    }

    func testOnboardingPolicySkipsUpgradingUsersAndCompletedState() {
        XCTAssertFalse(OnboardingPolicy.shouldShow(completed: true, backendInstalled: false, serversEmpty: true))
        XCTAssertFalse(OnboardingPolicy.shouldShow(completed: false, backendInstalled: true, serversEmpty: false))
        XCTAssertTrue(OnboardingPolicy.shouldShow(completed: false, backendInstalled: false, serversEmpty: true))
        XCTAssertTrue(OnboardingPolicy.shouldShow(completed: false, backendInstalled: true, serversEmpty: true))
    }

    func testMenuBarShieldIconStatesAndRetinaRendering() throws {
        let disconnected = MenuBarShieldIcon.render(state: .disconnected)
        XCTAssertEqual(disconnected.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(disconnected.isTemplate)

        let connected = MenuBarShieldIcon.render(state: .connected)
        XCTAssertEqual(connected.size, NSSize(width: 18, height: 18))
        XCTAssertFalse(connected.isTemplate)

        let connecting0 = MenuBarShieldIcon.render(state: .connecting(frame: 0))
        let connecting1 = MenuBarShieldIcon.render(state: .connecting(frame: 1))
        let connecting2 = MenuBarShieldIcon.render(state: .connecting(frame: 2))
        XCTAssertEqual(connecting0.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(connecting0.isTemplate)
        XCTAssertTrue(connecting1.isTemplate)
        XCTAssertTrue(connecting2.isTemplate)

        let error = MenuBarShieldIcon.render(state: .error)
        XCTAssertEqual(error.size, NSSize(width: 18, height: 18))
        XCTAssertFalse(error.isTemplate)

        // Render into a 2x Retina bitmap context (36x36 px) to verify crisp backing output,
        // color accuracy, and negative-space diagonal cut transparency.
        func renderRetinaRGBA(_ image: NSImage) -> [UInt8] {
            let width = 36
            let height = 36
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            pixels.withUnsafeMutableBytes { buffer in
                let ctx = CGContext(
                    data: buffer.baseAddress,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: width * 4,
                    space: colorSpace,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                )!
                ctx.scaleBy(x: 2.0, y: 2.0)
                let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = nsCtx
                image.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
                NSGraphicsContext.restoreGraphicsState()
            }
            return pixels
        }

        let connectedPixels = renderRetinaRGBA(connected)
        let errorPixels = renderRetinaRGBA(error)
        let frame0Pixels = renderRetinaRGBA(connecting0)
        let frame2Pixels = renderRetinaRGBA(connecting2)

        // Center pixel (9.0, 9.0) -> (18, 18) sits inside the negative-space diagonal cut: alpha == 0
        let centerOffset = (18 * 36 + 18) * 4
        XCTAssertEqual(connectedPixels[centerOffset + 3], 0)
        XCTAssertEqual(errorPixels[centerOffset + 3], 0)

        // Upper-left shield body (x=6.0, y=12.5 -> top-down px col=12, row=11) should have
        // emerald green in connected and dark red in error.
        let bodyOffset = (11 * 36 + 12) * 4
        XCTAssertGreaterThan(connectedPixels[bodyOffset + 1], connectedPixels[bodyOffset + 0]) // G > R
        XCTAssertGreaterThan(connectedPixels[bodyOffset + 3], 200)
        XCTAssertGreaterThan(errorPixels[bodyOffset + 0], errorPixels[bodyOffset + 1]) // R > G
        XCTAssertGreaterThan(errorPixels[bodyOffset + 3], 200)

        // Connecting frames 0 and 2 must differ as the halves close together
        XCTAssertNotEqual(frame0Pixels, frame2Pixels)

        // Cached NSImage instances must be returned by identity per normalized state
        XCTAssertTrue(MenuBarShieldIcon.render(state: .connected) === connected)
        XCTAssertTrue(MenuBarShieldIcon.render(state: .disconnected) === disconnected)
        XCTAssertTrue(MenuBarShieldIcon.render(state: .connecting(frame: 99)) === connecting2)
        XCTAssertTrue(MenuBarShieldIcon.render(state: .connecting(frame: -3)) === connecting0)
    }
}
