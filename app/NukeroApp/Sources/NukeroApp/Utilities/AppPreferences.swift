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
