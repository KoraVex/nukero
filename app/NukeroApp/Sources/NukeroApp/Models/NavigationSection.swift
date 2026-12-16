import Foundation

public enum NavigationSection: String, CaseIterable, Identifiable {
    case dashboard = "Обзор"
    case server = "Серверы"
    case apps = "Приложения"
    case websites = "Сайты и домены"
    case traffic = "Монитор трафика"
    case diagnostics = "Диагностика и логи"
    case settings = "Настройки"

    public var id: String { rawValue }

    /// Display name in the chosen language (the raw value is the stable Russian key).
    public var title: String { L(rawValue) }

    public var iconName: String {
        switch self {
        case .dashboard: return "shield.lefthalf.filled"
        case .apps: return "app.badge.checkmark"
        case .websites: return "globe"
        case .traffic: return "waveform.path.ecg"
        case .server: return "server.rack"
        case .diagnostics: return "stethoscope"
        case .settings: return "gearshape"
        }
    }

    /// Sections listed in the main block of the sidebar; `settings` sits apart under a divider.
    public static var primary: [NavigationSection] { allCases.filter { $0 != .settings } }
}
