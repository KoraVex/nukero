import XCTest
import CoreImage
import CoreImage.CIFilterBuiltins
@testable import VPNGuardApp

final class QRCodeDecoderTests: XCTestCase {
    private func makeQRImage(for text: String) throws -> CGImage {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else {
            throw XCTSkip("CIFilter.qrCodeGenerator returned nil")
        }
        // Scale x10 and add a generous white quiet zone so Vision detects reliably.
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let pad: CGFloat = 40
        let paddedExtent = scaled.extent.insetBy(dx: -pad, dy: -pad)
        let whiteBg = CIImage(color: .white).cropped(to: paddedExtent)
        let composed = scaled.composited(over: whiteBg)
        let context = CIContext()
        guard let cg = context.createCGImage(composed, from: paddedExtent) else {
            XCTFail("Failed to render CGImage for QR test")
            throw QRCodeDecoder.DecodeError.unreadableImage
        }
        return cg
    }

    func testRoundTripVlessQRCode() throws {
        let payload = "vless://00000000-0000-4000-8000-000000000001@203.0.113.10:443?security=reality&sni=example.com#TestNode"
        let cg = try makeQRImage(for: payload)
        let decoded = try QRCodeDecoder.decode(cgImage: cg)
        XCTAssertEqual(decoded, [payload])
    }

    func testRoundTripSubscriptionAndWireGuardQRCode() throws {
        let sub = "https://sub.example.com/api/v1/subscribe/demo-token"
        XCTAssertEqual(try QRCodeDecoder.decode(cgImage: try makeQRImage(for: sub)), [sub])

        let wg = "[Interface]\nPrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\n[Peer]\nEndpoint = 203.0.113.20:51820"
        XCTAssertEqual(try QRCodeDecoder.decode(cgImage: try makeQRImage(for: wg)), [wg])
    }

    func testUnsupportedQRPayloadIsFilteredOut() throws {
        let httpPayload = "http://insecure.example.com/sub"
        let decoded = try QRCodeDecoder.decode(cgImage: try makeQRImage(for: httpPayload))
        XCTAssertTrue(decoded.isEmpty)
        XCTAssertFalse(QRCodeDecoder.isSupportedPayload("hello world"))
        XCTAssertFalse(QRCodeDecoder.isSupportedPayload("http://example.com"))
        XCTAssertTrue(QRCodeDecoder.isSupportedPayload("trojan://secret@example.com:443"))
    }
}
