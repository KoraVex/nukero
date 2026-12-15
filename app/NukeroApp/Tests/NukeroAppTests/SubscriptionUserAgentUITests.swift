import Foundation
@testable import NukeroApp
import NukeroSchema
import XCTest

final class SubscriptionUserAgentUITests: XCTestCase {
    func testEveryOptionHasATitleAndOnlyNonDefaultHasAHint() {
        for option in SubscriptionUserAgent.allCases {
            XCTAssertFalse(option.title.isEmpty)
            XCTAssertEqual(option.hint == nil, option == .default)
        }
    }

    func testBadgeShownOnlyForNonDefaultStoredChoice() {
        XCTAssertNil(SubscriptionUserAgentBadge.title(forStored: "nukero"))
        XCTAssertNil(SubscriptionUserAgentBadge.title(forStored: ""))
        XCTAssertNil(SubscriptionUserAgentBadge.title(forStored: "garbage"))
        XCTAssertEqual(SubscriptionUserAgentBadge.title(forStored: "v2rayng"), SubscriptionUserAgent.v2rayng.title)
    }

    func testCLIHintIsReplacedByLocalizedSentence() {
        let raw = "Subscription returned an HTML page instead of a server list. \(SubscriptionUserAgent.errorHint)"
        let shown = NukeroService.localizedSubscriptionError(raw)
        XCTAssertFalse(shown.contains(SubscriptionUserAgent.errorHint))
        XCTAssertTrue(shown.contains("User-Agent"))
        XCTAssertEqual(NukeroService.localizedSubscriptionError("plain"), "plain")
    }
}
