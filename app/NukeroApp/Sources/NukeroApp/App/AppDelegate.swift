import AppKit
import Darwin

public final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Deep link waiting for the Control Center to present it (cold launch or window not yet shown).
    /// Main-thread only (AppKit delivers `open urls` and SwiftUI consumes on the main actor).
    @MainActor public static var deepLinkInbox = DeepLinkInbox()

    public func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { GitHubReleaseUpdater.shared.confirmLaunch() }
        // Ignore SIGPIPE so writing stdin to an early-exiting child process never terminates the app
        signal(SIGPIPE, SIG_IGN)
        // Dock tile is optional (Settings → Вид); the MenuBarExtra keeps the app reachable either way
        NSApp.setActivationPolicy(DockIconPreference.activationPolicy(showDockIcon: DockIconPreference.isShown()))
        MainActor.assumeIsolated { AppAppearance.stored().apply() }
        // A reopen through LaunchServices (`open`, Finder, Spotlight) or SwiftUI showing the window
        // can promote the app back to `.regular`; re-assert the saved choice whenever that may have happened.
        for name in [NSApplication.didBecomeActiveNotification, NSWindow.didBecomeKeyNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(reassertDockIconPreference), name: name, object: nil)
        }
    }

    @objc private func reassertDockIconPreference(_ notification: Notification) {
        MainActor.assumeIsolated { DockIconPreference.apply(showDockIcon: DockIconPreference.isShown()) }
    }

    public func application(_ application: NSApplication, open urls: [URL]) {
        guard let first = urls.first else { return }
        MainActor.assumeIsolated { Self.deepLinkInbox.receive(first) }
        NotificationCenter.default.post(name: .nukeroDeepLinkReceived, object: first)
        NotificationCenter.default.post(name: .nukeroOpenControlCenter, object: nil)
    }

    /// Dock icon click / repeated launch with no window on screen: SwiftUI's single `Window`
    /// scene does not reopen itself, so ask the scene to show the Control Center.
    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            NotificationCenter.default.post(name: .nukeroOpenControlCenter, object: nil)
        }
        return true
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // Do NOT terminate when main window is closed, keep running in menu bar
        return false
    }

    // The updater flushes before starting its short-lived monitor. Waiting on
    // MainActor tasks inside AppKit's nested termination loop can deadlock.
    @MainActor private static var updateExit = false

    @MainActor static func terminateAfterUpdateFlush() {
        updateExit = true
        defer { updateExit = false }
        NSApp.terminate(nil)
    }

    @MainActor private var terminationID: UUID?

    @MainActor public func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.updateExit { return .terminateNow }
        guard terminationID == nil else { return .terminateLater }
        let id = UUID()
        terminationID = id
        // A blocked filesystem operation must never keep AppKit waiting indefinitely.
        let timeout = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            finishTermination(sender, saved: false)
        }
        Task { @MainActor in
            let saved: Bool
            do {
                try await TrafficHistoryRecorder.shared.flush()
                saved = true
            } catch {
                saved = false
            }
            guard terminationID == id else { return }
            timeout.cancel()
            finishTermination(sender, saved: saved)
        }
        return .terminateLater
    }

    @MainActor private func finishTermination(_ sender: NSApplication, saved: Bool) {
        terminationID = nil
        var shouldQuit = saved
        if !saved {
            let alert = NSAlert()
            alert.messageText = L("История трафика не сохранена. Всё равно выйти?")
            alert.addButton(withTitle: L("Отмена"))
            alert.addButton(withTitle: L("Выйти из Nukero"))
            shouldQuit = alert.runModal() == .alertSecondButtonReturn
        }
        sender.reply(toApplicationShouldTerminate: shouldQuit)
    }
}

public extension Notification.Name {
    static let nukeroOpenControlCenter = Notification.Name("com.nukero.app.openControlCenter")
    static let nukeroDeepLinkReceived = Notification.Name("com.nukero.app.deepLinkReceived")
}
