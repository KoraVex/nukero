import Foundation
@testable import VPNGuardApp
import VPNGuardSchema
import XCTest

final class SubscriptionUserAgentUITests: XCTestCase {
    func testEveryOptionHasATitleAndOnlyNonDefaultHasAHint() {
        for option in SubscriptionUserAgent.allCases {
            XCTAssertFalse(option.title.isEmpty)
            XCTAssertEqual(option.hint == nil, option == .default)
        }
    }

    func testBadgeShownOnlyForNonDefaultStoredChoice() {
        XCTAssertNil(SubscriptionUserAgentBadge.title(forStored: "vpnguard"))
        XCTAssertNil(SubscriptionUserAgentBadge.title(forStored: ""))
        XCTAssertNil(SubscriptionUserAgentBadge.title(forStored: "garbage"))
        XCTAssertEqual(SubscriptionUserAgentBadge.title(forStored: "v2rayng"), SubscriptionUserAgent.v2rayng.title)
    }

    func testCLIHintIsReplacedByLocalizedSentence() {
        let raw = "Subscription returned an HTML page instead of a server list. \(SubscriptionUserAgent.errorHint)"
        let shown = VPNGuardService.localizedSubscriptionError(raw)
        XCTAssertFalse(shown.contains(SubscriptionUserAgent.errorHint))
        XCTAssertTrue(shown.contains("User-Agent"))
        XCTAssertEqual(VPNGuardService.localizedSubscriptionError("plain"), "plain")
    }
}
