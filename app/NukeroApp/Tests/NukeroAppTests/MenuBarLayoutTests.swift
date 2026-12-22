import AppKit
import XCTest
@testable import NukeroApp

final class MenuBarLayoutTests: XCTestCase {
    func testMenuBarProtocolIsShownOnceWithoutRenamingCustomProfiles() {
        let header = MenuBarServerHeader(
            name: "🇩🇪 Германия · свой (AmneziaWG)", protocolName: "amneziawg", place: "Frankfurt am Main, DE"
        )
        XCTAssertEqual(header.flag, "🇩🇪")
        XCTAssertEqual(header.title, "Германия · свой")
        XCTAssertEqual(header.subtitle, "AmneziaWG · Frankfurt am Main")

        let custom = MenuBarServerHeader(name: "VLESS (резерв)", protocolName: "vless")
        XCTAssertEqual(custom.title, "VLESS (резерв)")
        XCTAssertNil(custom.flag)
        XCTAssertNil(custom.subtitle)
        XCTAssertNil(MenuBarServerHeader(name: "Сервер не выбран", protocolName: nil).subtitle)
    }

    func testMenuBarSubtitleDropsOnlyTheCountryCode() {
        func place(_ value: String) -> String? {
            MenuBarServerHeader(name: "Work", protocolName: nil, place: value).subtitle
        }
        XCTAssertEqual(place("Frankfurt am Main, DE"), "Frankfurt am Main")
        XCTAssertEqual(place("Washington, District of Columbia"), "Washington, District of Columbia")
        XCTAssertEqual(place("DE"), "DE")
    }

    func testMenuBarDisclosureFitsRowsAndReservesSearchSpace() {
        let short = MenuBarServerListLayout(count: 3)
        XCTAssertEqual(short.viewportHeight, 94)
        XCTAssertEqual(short.height, 111)
        let ten = MenuBarServerListLayout(count: 10)
        XCTAssertFalse(ten.hasSearch)
        let searchable = MenuBarServerListLayout(count: 11)
        XCTAssertTrue(searchable.hasSearch)
        XCTAssertEqual(searchable.height - ten.height, 40)
        XCTAssertEqual(searchable.height, MenuBarServerListLayout(count: 500).height)
    }

    /// The system material behind the popover must not show outside the card's rounded corners.
    @MainActor
    func testMenuBarWindowClipsSystemBackingToCardCorners() throws {
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 120, height: 80))
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.gray.cgColor
        MenuBarWindowShape.apply(to: view)
        view.setFrameSize(NSSize(width: 120, height: 100))

        let context = try XCTUnwrap(CGContext(
            data: nil, width: 120, height: 100, bitsPerComponent: 8, bytesPerRow: 120 * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        try XCTUnwrap(view.layer).render(in: context)
        let pixels = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
        func alpha(_ x: Int, _ y: Int) -> UInt8 { pixels[(y * 120 + x) * 4 + 3] }
        for (x, y) in [(1, 1), (118, 1), (1, 98), (118, 98)] {
            XCTAssertEqual(alpha(x, y), 0, "corner \(x),\(y)")
        }
        XCTAssertEqual(alpha(60, 50), 255)
        XCTAssertEqual(alpha(60, 1), 255)
    }

    /// The window must not lag behind the card: the hosting view centres a shorter card in a taller window.
    func testMenuBarWindowFollowsCardHeightInTheSameLayoutPass() throws {
        let visible = try XCTUnwrap(NSScreen.main).visibleFrame
        let width = VGComponentTokens.Popover.width
        let window = NSWindow(
            contentRect: NSRect(x: visible.minX, y: visible.maxY - 400, width: width, height: 400),
            styleMask: .borderless, backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false

        let card = MenuBarWindowAnchor.CardSizeView()
        try XCTUnwrap(window.contentView).addSubview(card)
        let top = window.frame.maxY
        for height: CGFloat in [400, 310, 161.4, 250] {
            card.setFrameSize(NSSize(width: width, height: height))
            XCTAssertEqual(window.frame.size, NSSize(width: width, height: ceil(height)))
            XCTAssertEqual(window.frame.maxY, top)
        }
    }
}
