import Foundation
import XCTest
@testable import NukeroApp
import NukeroSchema

/// The Traffic Monitor groups connections by program, names macOS helpers in plain words,
/// explains each route and tracks per-program speed between snapshots.
final class TrafficAppGroupsTests: XCTestCase {
    private func conn(
        _ id: String,
        host: String,
        path: String?,
        proxy: Bool = true,
        down: Int64 = 100,
        up: Int64 = 10,
        rule: String? = "final"
    ) -> ClashConnection {
        ClashConnection(
            id: id,
            metadata: ClashMetadata(network: "tcp", destinationIP: "203.0.113.10", destinationPort: "443", host: host, dnsMode: "normal", processPath: path),
            upload: up,
            download: down,
            start: "2026-01-01T00:00:00Z",
            chains: [proxy ? "xray-upstream" : "direct"],
            rule: rule,
            rulePayload: ""
        )
    }

    func testGroupsByOuterAppBundleAndSortsByTraffic() {
        let connections = [
            conn("1", host: "api.example.com", path: "/Applications/Example.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper", down: 400),
            conn("2", host: "cdn.example.com", path: "/Applications/Example.app/Contents/MacOS/Example", down: 300),
            conn("3", host: "example.ru", path: "/Applications/Other.app/Contents/MacOS/Other", proxy: false, down: 50),
        ]
        let grouped = TrafficAggregator.aggregate(connections: connections, filter: .all, searchQuery: "").grouped
        let groups = TrafficAppGrouping.groups(from: grouped)

        XCTAssertEqual(groups.map(\.name), ["Example", "Other"])
        XCTAssertEqual(groups[0].id, "/Applications/Example.app")
        XCTAssertEqual(groups[0].sites.count, 2)
        XCTAssertEqual(groups[0].connectionCount, 2)
        XCTAssertEqual(groups[0].totalDownload, 700)
        XCTAssertEqual(groups[0].route, .proxy)
        XCTAssertEqual(groups[1].route, .direct)
        XCTAssertEqual(Set(groups[0].connectionIds), ["1", "2"])
    }

    func testMixedRouteWhenSitesSplit() {
        let connections = [
            conn("1", host: "a.example.com", path: "/Applications/Browser.app/Contents/MacOS/Browser", proxy: true),
            conn("2", host: "b.example.ru", path: "/Applications/Browser.app/Contents/MacOS/Browser", proxy: false),
        ]
        let grouped = TrafficAggregator.aggregate(connections: connections, filter: .all, searchQuery: "").grouped
        XCTAssertEqual(TrafficAppGrouping.groups(from: grouped).first?.route, .mixed)
        XCTAssertEqual(TrafficRouteKind.of([]), .proxy)
    }

    func testSystemHelpersGetReadableNames() {
        let webkit = TrafficProcessName.resolve(
            processPath: "/System/Library/Frameworks/WebKit.framework/Versions/A/XPCServices/com.apple.WebKit.Networking.xpc/Contents/MacOS/com.apple.WebKit.Networking",
            fallbackName: "com.apple.WebKit.Networking"
        )
        XCTAssertTrue(webkit.isSystem)
        XCTAssertNotEqual(webkit.name, "com.apple.WebKit.Networking")
        XCTAssertNotNil(webkit.note)

        let unknownSystem = TrafficProcessName.resolve(processPath: "/usr/libexec/somed", fallbackName: "somed")
        XCTAssertTrue(unknownSystem.isSystem)
        XCTAssertEqual(unknownSystem.name, "somed")

        let app = TrafficProcessName.resolve(processPath: "/Applications/Example.app/Contents/MacOS/Example", fallbackName: "Example")
        XCTAssertFalse(app.isSystem)
        XCTAssertEqual(app.name, "Example")
        XCTAssertNil(app.note)

        XCTAssertEqual(TrafficProcessName.resolve(processPath: nil, fallbackName: "proc").name, "proc")

        // sing-box adds the owning user to the path; it is not part of the name or the rule path.
        let owned = TrafficProcessName.resolve(processPath: "/usr/libexec/apsd (root)", fallbackName: "apsd (root)")
        XCTAssertEqual(owned.name, L("Уведомления Apple"))
        XCTAssertEqual(TrafficProcessName.cleanPath("/usr/libexec/syspolicyd (root)"), "/usr/libexec/syspolicyd")
        XCTAssertEqual(TrafficProcessName.cleanPath("/Applications/My App (Beta).app/Contents/MacOS/My App (user)"),
                       "/Applications/My App (Beta).app/Contents/MacOS/My App")
        XCTAssertEqual(TrafficAppGrouping.key(processPath: "/usr/libexec/apsd (root)", processName: "apsd"), "/usr/libexec/apsd")
    }

    func testRouteReasonFromSingBoxRules() {
        XCTAssertEqual(TrafficRouteReason.explain(rule: "final", host: "example.com", isProxy: true, userDomains: []), .catchAll(isProxy: true))
        XCTAssertEqual(TrafficRouteReason.explain(rule: nil, host: "example.com", isProxy: false, userDomains: []), .catchAll(isProxy: false))

        XCTAssertEqual(
            TrafficRouteReason.explain(rule: "process_path_regex=^/Applications/Example\\.app/.* => route(xray-upstream)", host: "a.example.com", isProxy: true, userDomains: []),
            .userApp("Example")
        )
        XCTAssertEqual(
            TrafficRouteReason.explain(rule: "domain_suffix=example.com => route(xray-upstream)", host: "api.example.com", isProxy: true, userDomains: ["example.com"]),
            .userSite("example.com")
        )
        // A grouped rule names the matching suffix, preferring the most specific one.
        XCTAssertEqual(
            TrafficRouteReason.explain(rule: "domain_suffix=[example.org api.example.org example.net] => route(direct)", host: "x.api.example.org", isProxy: false, userDomains: []),
            .site("api.example.org")
        )
        XCTAssertEqual(
            TrafficRouteReason.explain(rule: "domain_suffix=openai.com => route(xray-upstream)", host: "chat.openai.com", isProxy: true, userDomains: []),
            .preset(L("AI-сервисы через туннель"))
        )
        XCTAssertEqual(
            TrafficRouteReason.explain(rule: "rule_set=geosite-ru => route(direct)", host: "example.ru", isProxy: false, userDomains: []),
            .preset(L("Сервисы РФ напрямую"))
        )
        XCTAssertEqual(TrafficRouteReason.explain(rule: "ip_is_private=true => route(direct)", host: "192.168.1.1", isProxy: false, userDomains: []), .localNetwork)
        XCTAssertEqual(TrafficRouteReason.explain(rule: "ip_cidr=[203.0.113.0/24] => route(direct)", host: "203.0.113.5", isProxy: false, userDomains: []), .ipRule)
    }

    func testRateTrackerComputesSpeedAndKeepsHistory() {
        var tracker = TrafficRateTracker()
        let t0 = Date(timeIntervalSince1970: 1_000)
        tracker.record(["a": .init(down: 1_000, up: 100)], at: t0)
        XCTAssertTrue(tracker.rates.isEmpty, "the first snapshot only sets the baseline")

        tracker.record(["a": .init(down: 3_000, up: 300)], at: t0.addingTimeInterval(2))
        XCTAssertEqual(tracker.rates["a"], .init(down: 1_000, up: 100))
        XCTAssertEqual(tracker.history["a"], [1_000])

        // A closed connection drops out, so the total shrinks: the speed stays at zero, never negative.
        tracker.record(["a": .init(down: 500, up: 50)], at: t0.addingTimeInterval(3))
        XCTAssertEqual(tracker.rates["a"], .init(down: 0, up: 0))

        for i in 0..<40 {
            tracker.record(["a": .init(down: 500 + Int64(i + 1) * 10, up: 50)], at: t0.addingTimeInterval(4 + Double(i)))
        }
        XCTAssertEqual(tracker.history["a"]?.count, TrafficRateTracker.historyLength)

        // A program that is gone and idle is forgotten.
        tracker.record([:], at: t0.addingTimeInterval(100))
        tracker.record([:], at: t0.addingTimeInterval(101))
        XCTAssertNotNil(tracker.history["a"], "history keeps the recent non-zero samples")
    }

    func testTotalsSumPerProgram() {
        let totals = TrafficAppGrouping.totals(of: [
            conn("1", host: "a.example.com", path: "/Applications/Example.app/Contents/MacOS/Example", down: 100, up: 1),
            conn("2", host: "b.example.com", path: "/Applications/Example.app/Contents/MacOS/Example", down: 50, up: 2),
            conn("3", host: "c.example.com", path: nil, down: 7, up: 3),
        ])
        XCTAssertEqual(totals["/Applications/Example.app"], .init(down: 150, up: 3))
        XCTAssertEqual(totals.count, 2)
    }
}
