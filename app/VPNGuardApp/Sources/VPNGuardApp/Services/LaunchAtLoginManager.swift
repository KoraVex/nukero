import Foundation

public final class LaunchAtLoginManager: @unchecked Sendable {
    public static let shared = LaunchAtLoginManager()

    private let lock = NSLock()
    private var storedLastError: String?

    public var lastError: String? {
        lock.lock()
        defer { lock.unlock() }
        return storedLastError
    }

    private init() {}

    public var launchAgentPlistURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.vpnguard.app.plist")
    }

    public func isEnabled(plistURL: URL? = nil) -> Bool {
        let targetURL = plistURL ?? launchAgentPlistURL
        return FileManager.default.fileExists(atPath: targetURL.path)
    }

    public static func serializeLaunchAgentPlist(appPath: String) throws -> Data {
        let plistDict: [String: Any] = [
            "Label": "com.vpnguard.app",
            "ProgramArguments": [
                "/usr/bin/open",
                "-a",
                appPath
            ],
            "RunAtLoad": true,
            "ProcessType": "Interactive"
        ]
        return try PropertyListSerialization.data(
            fromPropertyList: plistDict,
            format: .xml,
            options: 0
        )
    }

    @discardableResult
    public func updateEnabled(
        _ enabled: Bool,
        plistURL: URL? = nil,
        appPath: String? = nil
    ) throws -> Bool {
        let targetURL = plistURL ?? launchAgentPlistURL
        do {
            if enabled {
                try installLaunchAgent(at: targetURL, appPath: appPath)
            } else {
                try removeLaunchAgent(at: targetURL)
            }
            setLastError(nil)
            return isEnabled(plistURL: targetURL)
        } catch {
            setLastError(error.localizedDescription)
            throw error
        }
    }

    @discardableResult
    public func setEnabled(_ enabled: Bool) -> Bool {
        do {
            return try updateEnabled(enabled)
        } catch {
            return isEnabled()
        }
    }

    private func installLaunchAgent(at targetURL: URL, appPath: String?) throws {
        let launchAgentsDir = targetURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: launchAgentsDir, withIntermediateDirectories: true)

        let resolvedAppPath = appPath
            ?? (Bundle.main.bundlePath.hasSuffix(".app") ? Bundle.main.bundlePath : "/Applications/VPNGuard.app")
        let plistData = try Self.serializeLaunchAgentPlist(appPath: resolvedAppPath)
        try plistData.write(to: targetURL, options: .atomic)
    }

    private func removeLaunchAgent(at targetURL: URL) throws {
        do {
            try FileManager.default.removeItem(at: targetURL)
        } catch let nsError as NSError {
            if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileNoSuchFileError {
                return
            }
            if nsError.domain == NSPOSIXErrorDomain && nsError.code == Int(ENOENT) {
                return
            }
            throw nsError
        }
    }

    private func setLastError(_ message: String?) {
        lock.lock()
        storedLastError = message
        lock.unlock()
    }
}
