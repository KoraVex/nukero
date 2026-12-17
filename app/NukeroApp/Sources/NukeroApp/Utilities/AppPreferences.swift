import AppKit
import Foundation

/// Light/dark choice for the whole app. `system` follows macOS; the Sakuga palette resolves per appearance.
public enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system, dark, light

    public static let defaultsKey = "appAppearance"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .system: return L("Как в системе")
        case .dark: return L("Тёмная")
        case .light: return L("Светлая")
        }
    }

    public static func stored(_ defaults: UserDefaults = .standard) -> AppAppearance {
        defaults.string(forKey: defaultsKey).flatMap(AppAppearance.init(rawValue:)) ?? .system
    }

    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .dark: return NSAppearance(named: .darkAqua)
        case .light: return NSAppearance(named: .aqua)
        }
    }

    /// Applies to every window, the menu bar popover and sheets.
    @MainActor
    public func apply() {
        NSApp.appearance = nsAppearance
    }
}

/// Switches for the macOS notifications Nukero posts on its own. Missing values mean «on».
public enum NotificationPreferences {
    /// Tunnel dropped under the armed kill-switch / recovered (`TunnelTransitionNotice`).
    public static let tunnelTransitionsKey = "notifyTunnelTransitions"
    /// NetWatch switched to a backup server or back (`ServerFailoverController`).
    public static let failoverSwitchesKey = "notifyFailoverSwitches"

    public static func isEnabled(_ key: String, defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }
}

/// Whether the app asks GitHub once a day for a new release. Missing means «on».
public enum UpdatePreferences {
    public static let autoCheckKey = "autoCheckUpdates"

    public static func autoCheckEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: autoCheckKey) as? Bool ?? true
    }
}

/// Whether Nukero shows its icon in the Dock. Missing means «on». The menu bar icon always stays,
/// so turning the Dock icon off never leaves the app unreachable.
public enum DockIconPreference {
    public static let defaultsKey = "showDockIcon"

    public static func isShown(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: defaultsKey) as? Bool ?? true
    }

    /// `.accessory` keeps menus, windows and the menu bar extra working, only without a Dock tile or ⌘Tab entry.
    public static func activationPolicy(showDockIcon: Bool) -> NSApplication.ActivationPolicy {
        showDockIcon ? .regular : .accessory
    }

    /// Switches the policy live. A policy change can drop the app's focus, so the
    /// window the user was looking at (Settings) is brought back to the front.
    @MainActor
    public static func apply(showDockIcon: Bool) {
        let policy = activationPolicy(showDockIcon: showDockIcon)
        guard NSApp.activationPolicy() != policy else { return }
        let keyWindow = NSApp.keyWindow
        NSApp.setActivationPolicy(policy)
        DispatchQueue.main.async {
            NSApp.activate()
            keyWindow?.makeKeyAndOrderFront(nil)
        }
    }
}

/// Owner's ping settings («Настройки → Основное → Проверка серверов»): probe target from the closed
/// `PingProbeTarget` list and a 5–15 s timeout. Sent to `server ping --json --stdin` and used by
/// «Проверить текущее соединение». Missing or invalid values fall back to `PingSettings.default`.
public enum PingPreferences {
    public static let targetKey = "pingProbeTarget"
    public static let timeoutKey = "pingTimeoutSec"

    public static func stored(_ defaults: UserDefaults = .standard) -> PingSettings {
        let target = defaults.string(forKey: targetKey).flatMap(PingProbeTarget.init(rawValue:)) ?? PingSettings.default.target
        let raw = defaults.object(forKey: timeoutKey) as? Int ?? PingSettings.defaultTimeoutSec
        let timeout = PingSettings.timeoutRange.contains(raw) ? raw : PingSettings.defaultTimeoutSec
        return PingSettings(target: target, timeoutSec: timeout)
    }
}
