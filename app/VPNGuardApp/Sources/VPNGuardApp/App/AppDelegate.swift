import AppKit
import Darwin

public final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Holds a deep link delivered before SwiftUI views mount (cold launch).
    public static var pendingDeepLinkURL: URL?

    public func applicationDidFinishLaunching(_ notification: Notification) {
        // Ignore SIGPIPE so writing stdin to an early-exiting child process never terminates the app
        signal(SIGPIPE, SIG_IGN)
        // Allow app to continue running in background as MenuBarExtra even if window is closed
        NSApp.setActivationPolicy(.regular)
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first else { return }
        Self.pendingDeepLinkURL = first
        NotificationCenter.default.post(name: .vpnguardDeepLinkReceived, object: first)
        NotificationCenter.default.post(name: .vpnguardOpenControlCenter, object: nil)
    }

    /// Dock icon click / repeated launch with no window on screen: SwiftUI's single `Window`
    /// scene does not reopen itself, so ask the scene to show the Control Center.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NotificationCenter.default.post(name: .vpnguardOpenControlCenter, object: nil)
        }
        return true
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Do NOT terminate when main window is closed, keep running in menu bar
        return false
    }
}

public extension Notification.Name {
    static let vpnguardOpenControlCenter = Notification.Name("com.vpnguard.app.openControlCenter")
    static let vpnguardDeepLinkReceived = Notification.Name("com.vpnguard.app.deepLinkReceived")
}
