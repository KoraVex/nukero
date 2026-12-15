import Darwin
import Foundation

/// Writes secret-bearing user exports (server configs, backups) so the bytes are never readable by
/// anyone but the owner at any moment: the temp file is created `0600` via `open(O_EXCL|O_NOFOLLOW)`
/// (mode re-applied with `fchmod`, ignoring umask), fully written and synced, then `rename(2)`d over
/// the destination. `rename` keeps the temp file's inode and mode, unlike `FileManager.replaceItemAt`,
/// which copies the old file's metadata (an existing `0644` file would stay world-readable).
enum PrivateFileWriter {
    struct WriteError: LocalizedError {
        let path: String
        let code: Int32
        var errorDescription: String? {
            L("Не удалось записать файл %@: %@", (path as NSString).lastPathComponent, String(cString: strerror(code)))
        }
    }

    static func write(_ data: Data, to url: URL) throws {
        let dest = url.path
        let dir = (dest as NSString).deletingLastPathComponent
        let tmp = (dir as NSString).appendingPathComponent(".vpnguard-\(UUID().uuidString).tmp")
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw WriteError(path: dest, code: errno) }
        var failure: Int32 = 0
        if fchmod(fd, 0o600) != 0 { failure = errno }
        if failure == 0 {
            failure = data.withUnsafeBytes { raw -> Int32 in
                guard let base = raw.baseAddress else { return 0 }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return errno
                    }
                    if n == 0 { return EIO }
                    offset += n
                }
                return 0
            }
        }
        if failure == 0, fsync(fd) != 0 { failure = errno }
        close(fd)
        if failure == 0, rename(tmp, dest) != 0 { failure = errno }
        if failure != 0 {
            unlink(tmp)
            throw WriteError(path: dest, code: failure)
        }
    }
}
