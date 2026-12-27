import Foundation
import XCTest
@testable import NukeroApp

/// Pins the String Catalog contract: every Russian source key used by the app has complete English
/// and Simplified Chinese translations with matching placeholders, and no Russian UI text bypasses `L()`.
final class LocalizationTests: XCTestCase {
    private static let packageRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    private static let sourcesRoot = packageRoot.appendingPathComponent("Sources/NukeroApp")
    private static let catalogURL = sourcesRoot.appendingPathComponent("Resources/Localizable.xcstrings")
    private static let translatedLanguages = ["en", "zh-Hans"]

    override func tearDown() {
        L10n.overrideForTesting("ru")
        super.tearDown()
    }

    // MARK: Catalog

    private struct Catalog: Decodable {
        struct Entry: Decodable {
            struct Localization: Decodable {
                struct Unit: Decodable { let state: String; let value: String }
                let stringUnit: Unit
            }
            let localizations: [String: Localization]?
        }
        let sourceLanguage: String
        let strings: [String: Entry]
    }

    private func loadCatalog() throws -> Catalog {
        try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: Self.catalogURL))
    }

    private static let placeholderRegex = try! NSRegularExpression(
        pattern: #"%(?:\d+\$)?[-+ #0]*\d*(?:\.\d+)?[@dfsilu]"#
    )

    private static func placeholders(_ text: String) -> [String] {
        let range = NSRange(text.startIndex..., in: text)
        return placeholderRegex.matches(in: text, range: range).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    func testCatalogSourceLanguageIsRussian() throws {
        XCTAssertEqual(try loadCatalog().sourceLanguage, "ru")
    }

    func testEveryCatalogKeyIsTranslatedWithMatchingPlaceholders() throws {
        let catalog = try loadCatalog()
        XCTAssertFalse(catalog.strings.isEmpty)
        for (key, entry) in catalog.strings {
            for language in Self.translatedLanguages {
                guard let unit = entry.localizations?[language]?.stringUnit else {
                    XCTFail("No \(language) translation for «\(key)»")
                    continue
                }
                XCTAssertEqual(unit.state, "translated", "\(language) «\(key)»")
                XCTAssertFalse(unit.value.trimmingCharacters(in: .whitespaces).isEmpty, "\(language) «\(key)»")
                XCTAssertEqual(Self.placeholders(unit.value), Self.placeholders(key), "\(language) «\(key)»")
                // Only the «.рф» domain name may stay in Cyrillic.
                let stripped = unit.value.replacingOccurrences(of: ".рф", with: "")
                XCTAssertNil(stripped.range(of: "[а-яА-ЯёЁ]", options: .regularExpression),
                             "\(language) translation of «\(key)» still contains Cyrillic")
            }
        }
    }

    // MARK: Sources

    private struct Literal {
        let file: String
        let value: String
        let preceding: String
        let line: String
    }

    private static let literalRegex = try! NSRegularExpression(pattern: #""((?:[^"\\\n]|\\.)*)""#)

    private static func unescape(_ raw: String) -> String {
        var out = ""
        var iterator = raw.makeIterator()
        while let ch = iterator.next() {
            guard ch == "\\", let next = iterator.next() else { out.append(ch); continue }
            switch next {
            case "n": out.append("\n")
            case "t": out.append("\t")
            case "(": out.append("\\(") // Keep the interpolation marker for testKeysDoNotInterpolate.
            default: out.append(next)
            }
        }
        return out
    }

    /// Cyrillic literals and all L() keys in app sources, outside comments and multi-line literals.
    private func localizationLiterals() throws -> [Literal] {
        var result: [Literal] = []
        let files = FileManager.default.enumerator(at: Self.sourcesRoot, includingPropertiesForKeys: nil)!
        for case let url as URL in files where url.pathExtension == "swift" {
            let text = try String(contentsOf: url, encoding: .utf8)
            let lines = text.components(separatedBy: "\n")
            var cleaned: [String] = []
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                cleaned.append(trimmed.hasPrefix("//") ? String(repeating: " ", count: line.count) : line)
            }
            let source = cleaned.joined(separator: "\n")
            let ns = source as NSString
            for match in Self.literalRegex.matches(in: source, range: NSRange(location: 0, length: ns.length)) {
                let raw = ns.substring(with: match.range(at: 1))
                let offset = match.range.location
                let isKey = offset >= 2 && ns.substring(with: NSRange(location: offset - 2, length: 2)) == "L("
                    && (offset == 2 || !CharacterSet.alphanumerics.contains(UnicodeScalar(ns.character(at: offset - 3)) ?? " "))
                guard isKey || raw.range(of: "[а-яА-ЯёЁ]", options: .regularExpression) != nil else { continue }
                let before = ns.substring(to: match.range.location)
                let preceding = String(before.suffix(80)).trimmingCharacters(in: .whitespacesAndNewlines)
                let lineStart = before.range(of: "\n", options: .backwards).map { before[$0.upperBound...] } ?? Substring(before)
                result.append(Literal(
                    file: url.lastPathComponent,
                    value: Self.unescape(raw),
                    preceding: preceding,
                    line: String(lineStart)
                ))
            }
        }
        return result
    }

    func testEveryRussianLiteralIsLocalizedOrAllowed() throws {
        let keys = Set(try loadCatalog().strings.keys)
        let literals = try localizationLiterals()
        XCTAssertGreaterThan(literals.count, 500, "the scan should see the app's L() keys")
        for literal in literals {
            let where_ = "\(literal.file): «\(literal.value.prefix(60))»"
            if literal.preceding.hasSuffix("L(") {
                XCTAssertTrue(keys.contains(literal.value), "Key missing from Localizable.xcstrings — \(where_)")
            } else if literal.line.range(of: #"^\s*case\s+\w+\s*=\s*$"#, options: .regularExpression) != nil {
                // Enum raw values are shown through `L(rawValue)`, so they are catalog keys too.
                XCTAssertTrue(keys.contains(literal.value), "Raw value missing from Localizable.xcstrings — \(where_)")
            } else if literal.preceding.hasSuffix("contains(") {
                // Matching user-entered names (country detection), not displayed text.
                continue
            } else if literal.file == "L10n.swift" && literal.value == "Русский" {
                continue
            } else {
                XCTFail("Russian text outside L() — \(where_)")
            }
        }
    }

    /// A key whose text left the code is removed from the catalog in the same change.
    func testCatalogHasNoUnusedKeys() throws {
        let used = Set(try localizationLiterals().map(\.value))
        for key in try loadCatalog().strings.keys {
            XCTAssertTrue(used.contains(key), "Unused key in Localizable.xcstrings: «\(key.prefix(60))»")
        }
    }

    func testKeysDoNotInterpolate() throws {
        XCTAssertTrue(Self.unescape(#"Hello \(name)"#).contains("\\("))
        for literal in try localizationLiterals() where literal.preceding.hasSuffix("L(") {
            XCTAssertFalse(literal.value.contains("\\("), "Use %@ arguments, not interpolation — \(literal.file)")
        }
    }

    // MARK: Runtime

    func testResolvesShippedTranslations() {
        L10n.overrideForTesting("en")
        XCTAssertEqual(L("Отмена"), "Cancel")
        XCTAssertEqual(L("Сервер «%@» добавлен (%@)", "Berlin", "VLESS"), "Server “Berlin” added (VLESS)")
        XCTAssertEqual(NavigationSection.dashboard.title, "Overview")

        L10n.overrideForTesting("zh-Hans")
        XCTAssertEqual(L("Отмена"), "取消")
        XCTAssertEqual(L("Сочетание: %@", "⌃⌥⌘V"), "快捷键：⌃⌥⌘V")

        L10n.overrideForTesting("ru")
        XCTAssertEqual(L("Отмена"), "Отмена")
        XCTAssertEqual(L("Сочетание: %@", "⌃⌥⌘V"), "Сочетание: ⌃⌥⌘V")
    }

    /// The catalog ships as-is and is read by L10n, whatever the toolchain does with String Catalogs.
    func testCatalogShipsRawInResourceBundle() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "Localizable", withExtension: "xcstrings"))
        let shipped = try XCTUnwrap(L10n.translations(fromCatalog: Data(contentsOf: url), language: "en"))
        let source = try XCTUnwrap(L10n.translations(fromCatalog: Data(contentsOf: Self.catalogURL), language: "en"))
        XCTAssertEqual(shipped, source)
        XCTAssertEqual(shipped.count, try loadCatalog().strings.count)
    }

    func testUnknownKeyFallsBackToSource() {
        L10n.overrideForTesting("en")
        XCTAssertEqual(L("Нет такого ключа %@", "x"), "Нет такого ключа x")
    }

    func testLanguageMatching() {
        XCTAssertEqual(L10n.match(preferred: ["ru-RU", "en-US"]), "ru")
        XCTAssertEqual(L10n.match(preferred: ["de-DE", "en-GB"]), "en")
        XCTAssertEqual(L10n.match(preferred: ["zh-Hans-CN"]), "zh-Hans")
        XCTAssertEqual(L10n.match(preferred: ["zh-Hant-TW"]), "zh-Hans")
        XCTAssertEqual(L10n.match(preferred: ["fr-FR"]), "en")
        XCTAssertEqual(L10n.match(preferred: []), "en")
    }

    func testEveryLanguageHasAMenuTitle() {
        L10n.overrideForTesting("en")
        XCTAssertEqual(AppLanguage.system.menuTitle, "System default")
        XCTAssertEqual(AppLanguage.allCases.map(\.rawValue), ["system", "ru", "en", "zh-Hans"])
        XCTAssertEqual(Set(AppLanguage.allCases.filter { $0 != .system }.map(\.rawValue)), Set(L10n.shipped))
    }
}
