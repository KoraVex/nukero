import Darwin
import Foundation
import Security
import NukeroSchema

/// Atomic file writes with deterministic ownership and permissions (never world-readable in flight).
public enum AtomicFile {
    public enum WriteError: Error, Equatable, CustomStringConvertible {
        case failed(String)
        public var description: String {
            if case .failed(let message) = self { return message }
            return "write failed"
        }
    }

    /// Writes `data` atomically to `path` with explicit `mode` (ignoring umask via `fchmod`).
    /// When running as root, sets owner to `root` and group to `groupName` (or `wheel` when nil/missing).
    public static func write(_ data: Data, to path: String, mode: mode_t = 0o644, groupName: String? = nil, sync: Bool = true) throws {
        let dir = (path as NSString).deletingLastPathComponent
        if !dir.isEmpty {
            try? FileManager.default.createDirectory(
                atPath: dir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o755]
            )
        }

        let tmp = "\(path).tmp_\(getpid())_\(UInt32.random(in: 0...UInt32.max))"
        let fd = open(tmp, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else {
            throw WriteError.failed("cannot create \(tmp): errno \(errno)")
        }

        var ok = true
        if !data.isEmpty {
            ok = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    offset += n
                }
                return true
            }
        }

        ok = ok && (fchmod(fd, mode) == 0)
        if ok && geteuid() == 0 {
            let gid = resolveGid(groupName: groupName)
            _ = fchown(fd, 0, gid)
        }
        if sync {
            ok = ok && (fsync(fd) == 0)
        }
        close(fd)

        guard ok, rename(tmp, path) == 0 else {
            let code = errno
            unlink(tmp)
            throw WriteError.failed("cannot write \(path): errno \(code)")
        }
        _ = chmod(path, mode)
    }

    /// Publishes `data` at `path` only if nothing exists there yet (write-once, race-free).
    /// Writes a fully synced temp file, then `link(2)`s it into place: `link` fails with `EEXIST`
    /// atomically, so concurrent creators can never overwrite each other's value.
    /// Returns `true` when this call created the file, `false` when another writer already had.
    @discardableResult
    public static func createExclusive(_ data: Data, at path: String, mode: mode_t = 0o600, groupName: String? = nil) throws -> Bool {
        let tmp = "\(path).excl_\(getpid())_\(UInt32.random(in: 0...UInt32.max))"
        try write(data, to: tmp, mode: mode, groupName: groupName)
        defer { unlink(tmp) }
        if link(tmp, path) == 0 {
            return true
        }
        let code = errno
        if code == EEXIST {
            return false
        }
        throw WriteError.failed("cannot create \(path): errno \(code)")
    }

    public static func writeText(_ content: String, to path: String, mode: mode_t = 0o644, groupName: String? = nil) throws {
        try write(Data(content.utf8), to: path, mode: mode, groupName: groupName)
    }

    public static func resolveGid(groupName: String?) -> gid_t {
        guard let groupName, !groupName.isEmpty else { return 0 }
        if let gr = getgrnam(groupName) {
            return gr.pointee.gr_gid
        }
        return 0
    }

    public static func resolveUid(userName: String?) -> uid_t {
        guard let userName, !userName.isEmpty else { return 0 }
        if let pw = getpwnam(userName) {
            return pw.pointee.pw_uid
        }
        return 0
    }
}

/// Private 0700 directory + 0600 JSON file for validating secret-bearing configs (Xray/sing-box/AWG).
public enum PrivateValidationDir {
    public struct Handle {
        public let directory: String
        public let filePath: String

        public func cleanup() {
            try? FileManager.default.removeItem(atPath: directory)
        }
    }

    public static func create(prefix: String, data: Data, paths: NukeroPaths = .system) throws -> Handle {
        var parentDir = NSTemporaryDirectory()
        var isDir: ObjCBool = false
        if geteuid() == 0 && FileManager.default.fileExists(atPath: paths.etcDir, isDirectory: &isDir) && isDir.boolValue {
            parentDir = paths.etcDir
        }
        let cleanParent = parentDir.hasSuffix("/") ? String(parentDir.dropLast()) : parentDir
        let template = "\(cleanParent)/\(prefix)XXXXXX"
        var buf = Array(template.utf8CString)
        guard let createdPtr = buf.withUnsafeMutableBufferPointer({ ptr -> UnsafeMutablePointer<CChar>? in
            guard let base = ptr.baseAddress else { return nil }
            return mkdtemp(base)
        }) else {
            throw AtomicFile.WriteError.failed("mkdtemp failed: errno \(errno)")
        }
        let dirPath = String(cString: createdPtr)
        _ = chmod(dirPath, 0o700)

        let filePath = (dirPath as NSString).appendingPathComponent("config.json")
        let fd = open(filePath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else {
            let code = errno
            try? FileManager.default.removeItem(atPath: dirPath)
            throw AtomicFile.WriteError.failed("cannot create validation file: errno \(code)")
        }
        var ok = true
        if !data.isEmpty {
            ok = data.withUnsafeBytes { raw -> Bool in
                guard let base = raw.baseAddress else { return true }
                var offset = 0
                while offset < raw.count {
                    let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                    if n < 0 {
                        if errno == EINTR { continue }
                        return false
                    }
                    if n == 0 { return false }
                    offset += n
                }
                return true
            }
        }
        ok = ok && (fchmod(fd, 0o600) == 0)
        close(fd)
        guard ok else {
            let code = errno
            try? FileManager.default.removeItem(atPath: dirPath)
            throw AtomicFile.WriteError.failed("cannot write validation file: errno \(code)")
        }
        return Handle(directory: dirPath, filePath: filePath)
    }
}

/// Manages the Clash API secret file (`0640 root:admin` on the system path, `0600` otherwise).
public enum ApiSecretStore {
    public static func generateHexToken(byteCount: Int = 16) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            for i in 0..<byteCount {
                bytes[i] = UInt8.random(in: 0...UInt8.max)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public static func getOrCreate(paths: NukeroPaths = .system, secretPath: String? = nil) -> String {
        let target = secretPath ?? paths.apiSecretPath
        let isSystemPath = (target == paths.apiSecretPath && target == NukeroPaths.system.apiSecretPath)
        let desiredMode: mode_t = (isSystemPath && geteuid() == 0) ? 0o640 : 0o600
        let groupName: String? = (isSystemPath && geteuid() == 0) ? "admin" : nil

        if FileManager.default.fileExists(atPath: target),
           let raw = try? String(contentsOfFile: target, encoding: .utf8) {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                if let groupName, geteuid() == 0 {
                    _ = chown(target, 0, AtomicFile.resolveGid(groupName: groupName))
                }
                _ = chmod(target, desiredMode)
                return token
            }
        }

        let token = generateHexToken(byteCount: 16)
        try? AtomicFile.writeText(token + "\n", to: target, mode: desiredMode, groupName: groupName)
        return token
    }
}
