import CoreRuntime
import Foundation

/// Size-based rotation of the netwatch log (delegates to `CoreRuntime.LogRotation`).
public enum NetWatchLogRotation {
    public static let backupMode: mode_t = 0o640

    /// Rotates `path` to `path.1` when it is larger than `maxBytes`. Returns `true` when it rotated.
    @discardableResult
    public static func rotateIfNeeded(path: String, maxBytes: UInt64) -> Bool {
        LogRotation.rotateInPlaceIfNeeded(path: path, maxBytes: maxBytes)
    }
}
