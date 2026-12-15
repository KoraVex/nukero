import Foundation

/// TLS certificate checks under Xray 26.11.9, shared by the backend parsers and the app preview.
///
/// Xray 26 removed `tlsSettings.allowInsecure: true` (a hard error at `run` and `-test`): the
/// peer certificate is always verified, either against system roots (optionally by an extra
/// name, `verifyPeerCertByName`) or against an explicit SHA-256 pin of the certificate
/// (`pinnedPeerCertSha256`), which also admits a self-signed certificate — but only that one.
/// So a link's `insecure=1` can never mean "skip verification" any more; with a pin it is
/// satisfied by the pin, without one it is ignored and verification stays on (fail-closed).
public enum TLSPinning {
    /// Share-link parameters carrying a certificate pin: Xray's own `pcs`, its long form, and
    /// Hysteria 2's `pinSHA256` (the same value: SHA-256 of the DER certificate, hex).
    public static let pinParams = ["pcs", "pinnedPeerCertSha256", "pinSHA256"]
    /// Share-link parameters carrying the name to verify the certificate by.
    public static let nameParams = ["vcn", "verifyPeerCertByName"]
    /// Share-link parameters asking to skip verification (no longer possible).
    public static let insecureParams = ["allowInsecure", "insecure", "skip-cert-verify"]

    public static let maxPins = 8

    public enum PinError: Error, Equatable, CustomStringConvertible {
        case invalidPin
        case tooManyPins
        case invalidName

        public var description: String {
            switch self {
            case .invalidPin:
                return "Invalid certificate pin: expected the certificate's SHA-256 as 64 hex characters (colons allowed), several separated by commas"
            case .tooManyPins:
                return "Too many certificate pins (at most \(TLSPinning.maxPins))"
            case .invalidName:
                return "Invalid certificate name (verifyPeerCertByName): expected host names separated by commas"
            }
        }
    }

    /// `1` / `true` / `yes`, case-insensitive (the share-link convention).
    public static func isTruthy(_ raw: String) -> Bool {
        ["1", "true", "yes"].contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Normalizes a pin list to Xray's canonical form: lowercase hex without colons, joined by
    /// commas. Base64 is rejected on purpose: other clients use base64 for SPKI (public-key)
    /// pins, a different hash — converting one would silently produce a pin that never matches.
    public static func normalizePins(_ raw: String) throws -> String {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !parts.isEmpty, parts.count <= maxPins else {
            throw parts.isEmpty ? PinError.invalidPin : PinError.tooManyPins
        }
        var out: [String] = []
        for part in parts {
            let hex = part.replacingOccurrences(of: ":", with: "").lowercased()
            guard hex.count == 64, hex.allSatisfy({ $0.isHexDigit && $0.isASCII }) else {
                throw PinError.invalidPin
            }
            if !out.contains(hex) { out.append(hex) }
        }
        return out.joined(separator: ",")
    }

    /// Normalizes `verifyPeerCertByName`: lowercase host names (a leading `*.` allowed), commas.
    public static func normalizeNames(_ raw: String) throws -> String {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        guard !parts.isEmpty, parts.count <= maxPins else { throw PinError.invalidName }
        for part in parts {
            let body = part.hasPrefix("*.") ? String(part.dropFirst(2)) : part
            let labels = body.split(separator: ".", omittingEmptySubsequences: false)
            guard !body.isEmpty, body.count <= 253,
                  labels.allSatisfy({ label in
                      (1...63).contains(label.count)
                          && label.allSatisfy { ($0.isLetter || $0.isNumber || $0 == "-") && $0.isASCII }
                          && label.first != "-" && label.last != "-"
                  }) else {
                throw PinError.invalidName
            }
        }
        return parts.joined(separator: ",")
    }
}
