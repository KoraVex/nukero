import XCTest
@testable import NukeroApp

/// Settings → Данные → «Удалить Nukero…»: how the elevated uninstaller is invoked.
final class AppUninstallerTests: XCTestCase {
    private let hostilePath = "/Applications/Nu kero's \"app\".app/Contents/Resources/backend/uninstall.sh; rm -rf ~"

    func testScriptPathTravelsOnlyAsArgvAfterTerminator() {
        let args = AppUninstaller.osascriptArguments(scriptPath: hostilePath)
        guard let terminator = args.firstIndex(of: "--") else {
            return XCTFail("osascript arguments must end the option list with --")
        }
        XCTAssertEqual(Array(args[(terminator + 1)...]), [hostilePath])
        let source = args[..<terminator]
        XCTAssertFalse(source.contains { $0.contains("Nu kero") || $0.contains("rm -rf") },
                       "the path must never be interpolated into AppleScript source")
    }

    func testEverySourceLineIsPassedWithDashE() {
        let args = AppUninstaller.osascriptArguments(scriptPath: "/x/uninstall.sh")
        let source = Array(args[..<args.firstIndex(of: "--")!])
        XCTAssertEqual(source.count % 2, 0)
        for index in stride(from: 0, to: source.count, by: 2) {
            XCTAssertEqual(source[index], "-e")
        }
        let lines = stride(from: 1, to: source.count, by: 2).map { source[$0] }
        XCTAssertEqual(lines.first, "on run argv")
        XCTAssertEqual(lines.last, "end run")
    }

    func testRunsBundledScriptThroughBashAsRootFromApp() {
        let args = AppUninstaller.osascriptArguments(scriptPath: "/x/uninstall.sh")
        let body = args.first { $0.hasPrefix("do shell script") } ?? ""
        XCTAssertTrue(body.contains("quoted form of (item 1 of argv)"))
        XCTAssertTrue(body.contains("/bin/bash "), "the script runs through bash, so a lost exec bit cannot break it")
        XCTAssertTrue(body.contains(" --from-app"), "without --from-app the script would kill this app mid-run")
        XCTAssertTrue(body.hasSuffix("with administrator privileges"))
        XCTAssertTrue(body.contains("cd / && "), "the script must not run from inside the bundle it deletes")
    }

    func testCancelledPasswordPromptSaysNothingChanged() {
        let message = AppUninstaller.describeFailure(status: 1, stderr: "execution error: User canceled. (-128)")
        XCTAssertEqual(message, L("Удаление отменено — пароль администратора не введён. Ничего не изменилось."))
    }

    func testFailureNamesTheLastLinesWithoutColorCodes() {
        let stderr = """
        [7/7] Removing DirectoryService users and groups (888, 889, 890)...
        \u{1B}[31m[!] macOS refused to delete: /Groups/nukero\u{1B}[0m
        [i] Give Terminal Full Disk Access, then run in Terminal:
            sudo dscl . -delete /Groups/nukero (1)

        """
        let message = AppUninstaller.describeFailure(status: 1, stderr: stderr)
        XCTAssertTrue(message.contains("sudo dscl . -delete /Groups/nukero"))
        XCTAssertTrue(message.contains("macOS refused to delete"))
        XCTAssertFalse(message.contains("\u{1B}"))
    }

    func testFailureWithoutOutputNamesTheExitCode() {
        XCTAssertEqual(AppUninstaller.describeFailure(status: 5, stderr: "  \n"),
                       L("Не удалось удалить Nukero (код %@).", "5"))
    }

    func testRecoveryFailureNamesTheRemainingStep() {
        let message = AppUninstaller.describeFailure(status: 1, stderr: "Uninstall stopped: DNS backup still pending. Recovery files retained.")
        XCTAssertTrue(message.contains("DNS backup still pending"))
        XCTAssertTrue(message.contains("Recovery files retained"))
    }

    func testBundleWithoutScriptHasNoUninstaller() {
        XCTAssertNil(AppUninstaller.bundledScriptURL(in: Bundle(for: Self.self)))
    }

    func testSheetListsWhatGoesAndWhatStays() {
        XCTAssertFalse(UninstallSheet.removedItems.isEmpty)
        XCTAssertTrue(UninstallSheet.keptItems.contains { $0.contains("~/.nukero-backup") })
    }
}
