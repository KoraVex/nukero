import Darwin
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
        if let existing = readDeviceId(paths.deviceIdPath) {
            return existing
        }
        let fresh = try randomDeviceId()
        // Write-once: if a concurrent root-CLI won the race, adopt its key instead of
        // overwriting it, so every caller derives the same HWID for an origin.
        let created = try AtomicFile.createExclusive(fresh, at: paths.deviceIdPath, mode: 0o600)
        if created {
            return fresh
        }
        if let winner = readDeviceId(paths.deviceIdPath) {
            return winner
        }
        // A file exists but is not a valid 32-byte key (truncated/corrupt): replace it once.
        try AtomicFile.write(fresh, to: paths.deviceIdPath, mode: 0o600)
        return fresh
    }

    private static func randomDeviceId() throws -> Data {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw ServerCoreError.message("Failed to generate random device_id (\(status))")
        }
        return Data(bytes)
    }

    /// Reads the key without following symlinks; anything but a 32-byte regular file is ignored.
    private static func readDeviceId(_ path: String) -> Data? {
        let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG, st.st_size == 32 else {
            return nil
        }
        var buf = [UInt8](repeating: 0, count: 33)
        let n = read(fd, &buf, buf.count)
        guard n == 32 else { return nil }
        return Data(buf.prefix(32))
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
