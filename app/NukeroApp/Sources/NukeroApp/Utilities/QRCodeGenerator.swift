import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation

/// Generates QR code `NSImage` for server export payloads.
///
/// Capacity thresholds:
/// - `<= 1200` UTF-8 bytes -> error correction level `M`
/// - `1201...2200` UTF-8 bytes -> error correction level `L`
/// - `> 2200` UTF-8 bytes -> returns `nil` (caller falls back to Copy / Save to File)
public enum QRCodeGenerator {
    public static let mediumLevelMaxBytes = 1200
    public static let lowLevelMaxBytes = 2200

    public enum CorrectionLevel: String, Equatable, Sendable {
        case M
        case L
    }

    public static func correctionLevel(for payload: String) -> CorrectionLevel? {
        let count = payload.utf8.count
        guard count > 0 else { return nil }
        if count <= mediumLevelMaxBytes { return .M }
        if count <= lowLevelMaxBytes { return .L }
        return nil
    }

    public static func generate(from payload: String, scale: CGFloat = 8.0) -> NSImage? {
        guard let level = correctionLevel(for: payload) else { return nil }
        let data = Data(payload.utf8)
        let filter = CIFilter.qrCodeGenerator()
        filter.message = data
        filter.correctionLevel = level.rawValue

        guard let output = filter.outputImage else { return nil }
        let transformed = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.useSoftwareRenderer: false])
        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else {
            return nil
        }
        return NSImage(cgImage: cgImage, size: NSSize(width: transformed.extent.width, height: transformed.extent.height))
    }
}
