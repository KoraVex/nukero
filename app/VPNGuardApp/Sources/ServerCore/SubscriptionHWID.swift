import BypassProbeCore
import CoreRuntime
import CryptoKit
import Foundation
import Security
import VPNGuardSchema

/// Opt-in per-origin HWID derivation for subscription panels (ADR 0005 v2).
///
/// - Device key (`/var/db/vpnguard/device_id`, 32 random bytes, `0600`) is lazily created by root-CLI.
/// - `X-HWID` is derived via `HMAC-SHA256(device_id, "vpnguard-hwid-v1|" + normalizedOrigin)` formatted as UUID.
/// - Same provider origin -> same stable HWID across re-imports; different origins -> unlinkable HWIDs.
/// - Only the derived `X-HWID` header is passed to the unprivileged `nobody` worker; it never sees `device_id`.
public enum SubscriptionHWID {
    public static let domainPrefix = "vpnguard-hwid-v1|"

    public static func loadOrCreateDeviceId(paths: VPNGuardPaths = .system) throws -> Data {
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.deviceIdPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: paths.deviceIdPath)),
           data.count == 32 {
            return data
        }
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw ServerCoreError.message("Failed to generate random device_id (\(status))")
        }
        let data = Data(bytes)
        try AtomicFile.write(data, to: paths.deviceIdPath, mode: 0o600)
        return data
    }

    public static func deriveHWID(deviceId: Data, url: URL) -> String {
        let origin = SubscriptionFetcher.normalizedOrigin(of: url)
        let key = SymmetricKey(data: deviceId)
        let mac = HMAC<SHA256>.authenticationCode(
            for: Data((domainPrefix + origin).utf8),
            using: key
        )
        let b = Array(mac.prefix(16))
        // Format first 16 bytes as canonical RFC 4122 UUID string (v5-like variant bits for compatibility).
        var uuidBytes = b
        uuidBytes[6] = (uuidBytes[6] & 0x0F) | 0x50
        uuidBytes[8] = (uuidBytes[8] & 0x3F) | 0x80
        return String(
            format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            uuidBytes[0], uuidBytes[1], uuidBytes[2], uuidBytes[3],
            uuidBytes[4], uuidBytes[5],
            uuidBytes[6], uuidBytes[7],
            uuidBytes[8], uuidBytes[9],
            uuidBytes[10], uuidBytes[11], uuidBytes[12], uuidBytes[13], uuidBytes[14], uuidBytes[15]
        )
    }

    public static func headers(for url: URL, paths: VPNGuardPaths = .system) -> [(String, String)] {
        guard let deviceId = try? loadOrCreateDeviceId(paths: paths) else {
            return []
        }
        let hwid = deriveHWID(deviceId: deviceId, url: url)
        let osVer = ProcessInfo.processInfo.operatingSystemVersion
        let verStr = "\(osVer.majorVersion).\(osVer.minorVersion).\(osVer.patchVersion)"
        return [
            ("X-HWID", hwid),
            ("X-Device-OS", "macOS"),
            ("X-Ver-OS", verStr),
            ("X-Device-Model", "Mac"),
        ]
    }
}
