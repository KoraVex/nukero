import Foundation
import Vision
import AppKit

/// Decodes Nukero-compatible QR payloads from images using Apple's Vision framework
/// (zero external dependencies). Decoded payloads are only returned as text for the
/// standard import input field and are never auto-applied.
public enum QRCodeDecoder {
    public enum DecodeError: Error, Equatable, LocalizedError {
        case unreadableImage
        case fileTooLarge
        case noImageInPasteboard
        case noSupportedQRCodeFound

        public var errorDescription: String? {
            switch self {
            case .unreadableImage:
                return L("Не удалось прочитать изображение")
            case .fileTooLarge:
                return L("Изображение слишком большое (максимум 20 МиБ)")
            case .noImageInPasteboard:
                return L("В буфере обмена нет изображения")
            case .noSupportedQRCodeFound:
                return L("QR-код с поддерживаемой ссылкой или конфигурацией не найден")
            }
        }
    }

    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "heic"]
    public static let maxImageBytes: Int = 20 * 1024 * 1024

    private static let supportedPrefixes: [String] = [
        "vless://",
        "trojan://",
        "vmess://",
        "ss://",
        "vpn://",
        "https://",
        "[interface]",
    ]

    public static func isSupportedPayload(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let lower = trimmed.lowercased()
        return supportedPrefixes.contains { lower.hasPrefix($0) }
    }

    /// Detects all QR codes in `cgImage` and returns unique payloads matching Nukero formats.
    public static func decode(cgImage: CGImage, accept: (String) -> Bool = isSupportedPayload) throws -> [String] {
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]

        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([request])

        let observations = request.results ?? []
        var unique: [String] = []
        var seen: Set<String> = []
        for obs in observations {
            guard let payload = obs.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  accept(payload),
                  !seen.contains(payload) else {
                continue
            }
            seen.insert(payload)
            unique.append(payload)
        }
        return unique
    }

    public static func decode(imageData: Data, accept: (String) -> Bool = isSupportedPayload) throws -> [String] {
        guard let nsImage = NSImage(data: imageData) else {
            throw DecodeError.unreadableImage
        }
        var rect = NSRect(origin: .zero, size: nsImage.size)
        guard let cgImage = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            throw DecodeError.unreadableImage
        }
        return try decode(cgImage: cgImage, accept: accept)
    }

    public static func decode(fileURL: URL, accept: (String) -> Bool = isSupportedPayload) throws -> [String] {
        let scoped = fileURL.startAccessingSecurityScopedResource()
        defer { if scoped { fileURL.stopAccessingSecurityScopedResource() } }
        let values = try fileURL.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true else {
            throw DecodeError.unreadableImage
        }
        if let size = values.fileSize, size > maxImageBytes {
            throw DecodeError.fileTooLarge
        }
        let data = try Data(contentsOf: fileURL, options: .mappedIfSafe)
        guard data.count <= maxImageBytes else {
            throw DecodeError.fileTooLarge
        }
        let payloads = try decode(imageData: data, accept: accept)
        guard !payloads.isEmpty else {
            throw DecodeError.noSupportedQRCodeFound
        }
        return payloads
    }

    public static func decodeFromPasteboard(_ pasteboard: NSPasteboard = .general, accept: (String) -> Bool = isSupportedPayload) throws -> [String] {
        if let tiff = pasteboard.data(forType: .tiff) {
            let payloads = try decode(imageData: tiff, accept: accept)
            if !payloads.isEmpty { return payloads }
            throw DecodeError.noSupportedQRCodeFound
        }
        if let png = pasteboard.data(forType: .png) {
            let payloads = try decode(imageData: png, accept: accept)
            if !payloads.isEmpty { return payloads }
            throw DecodeError.noSupportedQRCodeFound
        }
        if let img = NSImage(pasteboard: pasteboard), let tiff = img.tiffRepresentation {
            let payloads = try decode(imageData: tiff, accept: accept)
            if !payloads.isEmpty { return payloads }
            throw DecodeError.noSupportedQRCodeFound
        }
        throw DecodeError.noImageInPasteboard
    }
}
