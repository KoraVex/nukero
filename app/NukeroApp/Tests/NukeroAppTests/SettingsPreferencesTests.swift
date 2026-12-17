import XCTest
@testable import NukeroApp

final class SettingsPreferencesTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "SettingsPreferencesTests-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testAppearanceFollowsSystemUntilChosen() {
        XCTAssertEqual(AppAppearance.stored(defaults), .system)
        XCTAssertNil(AppAppearance.system.nsAppearance)

        defaults.set(AppAppearance.dark.rawValue, forKey: AppAppearance.defaultsKey)
        XCTAssertEqual(AppAppearance.stored(defaults), .dark)
        XCTAssertEqual(AppAppearance.dark.nsAppearance?.name, .darkAqua)

        defaults.set("sepia", forKey: AppAppearance.defaultsKey)
        XCTAssertEqual(AppAppearance.stored(defaults), .system, "an unknown stored value falls back to the system look")
    }

    func testNotificationsAreOnUntilTurnedOff() {
        for key in [NotificationPreferences.tunnelTransitionsKey, NotificationPreferences.failoverSwitchesKey] {
            XCTAssertTrue(NotificationPreferences.isEnabled(key, defaults: defaults))
            defaults.set(false, forKey: key)
            XCTAssertFalse(NotificationPreferences.isEnabled(key, defaults: defaults))
        }
    }

    func testAutomaticUpdateCheckIsOnUntilTurnedOff() {
        XCTAssertTrue(UpdatePreferences.autoCheckEnabled(defaults))
        defaults.set(false, forKey: UpdatePreferences.autoCheckKey)
        XCTAssertFalse(UpdatePreferences.autoCheckEnabled(defaults))
    }

    func testDockIconIsShownUntilTurnedOff() {
        XCTAssertTrue(DockIconPreference.isShown(defaults))
        XCTAssertEqual(DockIconPreference.activationPolicy(showDockIcon: DockIconPreference.isShown(defaults)), .regular)

        defaults.set(false, forKey: DockIconPreference.defaultsKey)
        XCTAssertFalse(DockIconPreference.isShown(defaults))
        XCTAssertEqual(DockIconPreference.activationPolicy(showDockIcon: false), .accessory,
                       "without a Dock icon the app stays an accessory, so the menu bar icon keeps it reachable")

        defaults.set(true, forKey: DockIconPreference.defaultsKey)
        XCTAssertTrue(DockIconPreference.isShown(defaults))
    }

    func testLicenseListReadsBundledFolderWithReadableTitles() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("licenses-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for name in ["sing-box.LICENSE", "Xray-core.LICENSE", ".DS_Store", "future.txt"] {
            try Data("text".utf8).write(to: dir.appendingPathComponent(name))
        }

        let licenses = BundledLicense.load(from: dir)
        XCTAssertEqual(licenses.map(\.id), ["future.txt", "sing-box.LICENSE", "Xray-core.LICENSE"])
        XCTAssertEqual(licenses.first { $0.id == "sing-box.LICENSE" }?.title, "sing-box · GPL-3.0")
        XCTAssertEqual(licenses.first { $0.id == "future.txt" }?.title, "future.txt")
        XCTAssertTrue(BundledLicense.load(from: dir.appendingPathComponent("missing")).isEmpty)
    }
}
