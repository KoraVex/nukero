import Foundation
import os

/// Interface languages shipped in `Resources/Localizable.xcstrings` (Russian is the source language:
/// its keys are the Russian texts themselves).
public enum AppLanguage: String, CaseIterable, Identifiable, Sendable {
    case system
    case russian = "ru"
    case english = "en"
    case chinese = "zh-Hans"

    public var id: String { rawValue }

    /// Each language names itself, so the picker is readable whatever is selected.
    public var menuTitle: String {
        switch self {
        case .system: return L("Как в системе")
        case .russian: return "Русский"
        case .english: return "English"
        case .chinese: return "简体中文"
        }
    }
}

/// Localization with an explicit language: the system's by default, or the one chosen in the app.
///
/// The choice is read once at launch (UI text is built from it), so switching asks for a restart.
/// Keys are format strings (`%@`); every argument is passed already rendered as a `String`.
/// Translations are read straight from the bundled `Localizable.xcstrings`, so the result never
/// depends on whether the toolchain compiles String Catalogs.
public enum L10n {
    /// UserDefaults key of the in-app choice; absent means "as the system".
    public static let preferenceKey = "appLanguage"
    static let shipped = ["ru", "en", "zh-Hans"]
    private static let spmResourceBundleName = "NukeroApp_NukeroApp.bundle"
    private static let catalogName = "Localizable"

    private final class TableBox: Sendable {
        let code: String
        let locale: Locale
        let table: [String: String]?

        init(code: String, table: [String: String]?) {
            self.code = code
            self.table = table
            switch code {
            case "ru": self.locale = Locale(identifier: "ru_RU")
            case "zh-Hans": self.locale = Locale(identifier: "zh_Hans_CN")
            default: self.locale = Locale(identifier: "en_US")
            }
        }
    }

    private static let state = OSAllocatedUnfairLock<TableBox?>(initialState: nil)

    /// The in-app choice stored in UserDefaults.
    public static var preference: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: preferenceKey) ?? "") ?? .system
    }

    /// Stores the choice; also sets the app's `AppleLanguages` so system-drawn text (alerts, file
    /// panels, number formats) follows it. Takes effect on the next launch.
    public static func setPreference(_ language: AppLanguage) {
        let defaults = UserDefaults.standard
        if language == .system {
            defaults.removeObject(forKey: preferenceKey)
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set(language.rawValue, forKey: preferenceKey)
            defaults.set([language.rawValue], forKey: "AppleLanguages")
        }
    }

    /// Best shipped language for a list of preferred languages; English when none matches.
    public static func match(preferred: [String]) -> String {
        for raw in preferred {
            let lowered = raw.lowercased()
            if lowered.hasPrefix("ru") { return "ru" }
            if lowered.hasPrefix("en") { return "en" }
            if lowered.hasPrefix("zh") {
                // Traditional-script locales still read Simplified better than English.
                return "zh-Hans"
            }
        }
        return "en"
    }

    /// Language code in use for this process.
    public static var languageCode: String { current.code }

    /// Locale for dates and numbers in the chosen language.
    public static var locale: Locale { current.locale }

    /// Tests pin Russian (the source language) so they never depend on the machine's language.
    public static func overrideForTesting(_ code: String?) {
        let box = code.map { TableBox(code: $0, table: table(for: $0)) }
        state.withLock { $0 = box }
    }

    public static func string(_ key: String) -> String {
        current.table?[key] ?? key
    }

    private static var current: TableBox {
        if let existing = state.withLock({ $0 }) {
            return existing
        }
        let choice = preference
        let code = choice == .system ? match(preferred: systemPreferredLanguages()) : choice.rawValue
        let created = TableBox(code: code, table: table(for: code))
        return state.withLock { slot in
            if let existing = slot { return existing }
            slot = created
            return created
        }
    }

    /// The user's languages ignoring this app's own `AppleLanguages` override.
    private static func systemPreferredLanguages() -> [String] {
        if let global = UserDefaults(suiteName: UserDefaults.globalDomain)?.array(forKey: "AppleLanguages") as? [String], !global.isEmpty {
            return global
        }
        return Locale.preferredLanguages
    }

    /// Translations of one language from the catalog; `nil` for Russian (keys are the source text)
    /// or when the catalog is missing, so the UI falls back to the Russian keys, never to blanks.
    private static func table(for code: String) -> [String: String]? {
        guard code != "ru",
              let url = resourceBundle()?.url(forResource: catalogName, withExtension: "xcstrings"),
              let data = try? Data(contentsOf: url) else { return nil }
        return translations(fromCatalog: data, language: code)
    }

    /// Parses a String Catalog (`strings.<key>.localizations.<code>.stringUnit.value`).
    static func translations(fromCatalog data: Data, language code: String) -> [String: String]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let strings = root["strings"] as? [String: Any] else { return nil }
        var table: [String: String] = [:]
        table.reserveCapacity(strings.count)
        for (key, entry) in strings {
            guard let localizations = (entry as? [String: Any])?["localizations"] as? [String: Any],
                  let unit = (localizations[code] as? [String: Any])?["stringUnit"] as? [String: Any],
                  let value = unit["value"] as? String, !value.isEmpty else { continue }
            table[key] = value
        }
        return table
    }

    /// The SwiftPM resource bundle in a packaged `.app` (`Contents/Resources/…bundle`) or a SwiftPM
    /// build directory, without SwiftPM's `fatalError` when it is missing.
    private static func resourceBundle() -> Bundle? {
        if let resources = Bundle.main.resourceURL,
           let nested = Bundle(url: resources.appendingPathComponent(spmResourceBundleName)) {
            return nested
        }
        if let root = Bundle(url: Bundle.main.bundleURL.appendingPathComponent(spmResourceBundleName)) {
            return root
        }
        if !Bundle.main.bundlePath.hasSuffix(".app") {
            return Bundle.module
        }
        return nil
    }
}

/// Localized text for a Russian source key; `%@` placeholders take already-rendered strings.
public func L(_ key: String, _ args: String...) -> String {
    let format = L10n.string(key)
    if args.isEmpty { return format }
    return String(format: format, arguments: args.map { $0 as CVarArg })
}
