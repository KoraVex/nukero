import Foundation

/// Byte limits include JSON escaping on both legs of the administrator transport.
public enum BackupLimits {
    public static let servers = 2_000
    public static let archive = 3 * 1024 * 1024
    public static let exportRequest = 2 * 1024 * 1024
    public static let restoreRequest = 4 * 1024 * 1024
    public static let response = 4 * 1024 * 1024
    public static let maximumIterations: UInt32 = 1_200_000

    public static func accepts(_ value: String, password: String) -> Bool {
        guard value.utf8.count <= archive,
              let request = try? JSONSerialization.data(withJSONObject: ["password": password, "archive": value])
        else { return false }
        return request.count <= restoreRequest
    }
}
