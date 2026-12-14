import AppKit
import CoreGraphics
import Observation
import Foundation

/// 43-frame painted liquid toggle sprite sheet (300x325 source per frame, 8 columns),
/// loaded lazily from bundled Resources and downsampled off the main thread to 212x230 (2x display size).
@MainActor
@Observable
public final class SakugaToggleSpriteCache {
    public static let shared = SakugaToggleSpriteCache()

    public private(set) var frames: [CGImage] = []
    @ObservationIgnored private var isLoading = false

    private init() {}

    public func ensureLoaded() {
        guard frames.isEmpty, !isLoading else { return }
        isLoading = true
        Task.detached(priority: .userInitiated) {
            let decoded = SakugaToggleSprites.decodeAndDownsampleFrames()
            await MainActor.run {
                self.frames = decoded
                self.isLoading = false
            }
        }
    }
}

public enum SakugaToggleSprites {
    public static let frameCount = 43
    public static let frameWidth = 300
    public static let frameHeight = 325
    public static let targetWidth = 212
    public static let targetHeight = 230
    public static let columns = 8
    public static let fps: Double = 30.0
    public static let onSequence: [Int] = Array(0..<43)
    public static let offSequence: [Int] = Array((0...11).reversed())

    private static let resourceName = "sakuga_toggle_frames"
    private static let resourceExtension = "webp"
    private static let spmResourceBundleName = "VPNGuardApp_VPNGuardApp.bundle"

    /// Resolves the bundled WebP sprite sheet URL safely in both packaged `.app` bundles
    /// (`Contents/Resources/VPNGuardApp_VPNGuardApp.bundle`) and SwiftPM test/CLI runs (`Bundle.module`)
    /// without ever triggering SwiftPM's `fatalError` when the build directory is absent.
    public static func spriteSheetURL() -> URL? {
        if let appResourcesURL = Bundle.main.resourceURL {
            let nestedBundleURL = appResourcesURL.appendingPathComponent(spmResourceBundleName)
            if let nestedBundle = Bundle(url: nestedBundleURL),
               let url = nestedBundle.url(forResource: resourceName, withExtension: resourceExtension) {
                return url
            }
            if let directURL = Bundle.main.url(forResource: resourceName, withExtension: resourceExtension) {
                return directURL
            }
        }

        let rootBundleURL = Bundle.main.bundleURL.appendingPathComponent(spmResourceBundleName)
        if let rootBundle = Bundle(url: rootBundleURL),
           let url = rootBundle.url(forResource: resourceName, withExtension: resourceExtension) {
            return url
        }

        if !Bundle.main.bundlePath.hasSuffix(".app") {
            return Bundle.module.url(forResource: resourceName, withExtension: resourceExtension)
        }
        return nil
    }

    /// Lazily reads the bundled WebP sprite sheet and downsamples each frame to 212x230.
    /// Safe to call from any background thread. Returns `[]` on failure (never `fatalError`).
    public static func decodeAndDownsampleFrames() -> [CGImage] {
        guard let url = spriteSheetURL(),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let image = NSImage(data: data),
              let cgSheet = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            return []
        }

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        var result: [CGImage] = []
        result.reserveCapacity(frameCount)

        for i in 0..<frameCount {
            let col = i % columns
            let row = i / columns
            let cropRect = CGRect(
                x: col * frameWidth,
                y: row * frameHeight,
                width: frameWidth,
                height: frameHeight
            )
            guard let cropped = cgSheet.cropping(to: cropRect),
                  let ctx = CGContext(
                    data: nil,
                    width: targetWidth,
                    height: targetHeight,
                    bitsPerComponent: 8,
                    bytesPerRow: 0,
                    space: colorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                continue
            }
            ctx.interpolationQuality = .high
            ctx.draw(cropped, in: CGRect(x: 0, y: 0, width: targetWidth, height: targetHeight))
            if let scaled = ctx.makeImage() {
                result.append(scaled)
            }
        }
        return result
    }
}
