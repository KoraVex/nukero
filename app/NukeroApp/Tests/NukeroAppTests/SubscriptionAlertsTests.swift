import Foundation
@testable import NukeroApp
import NukeroSchema
import XCTest

final class SubscriptionAlertsTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let day: Int64 = 86_400
    private let gb: Int64 = 1_000_000_000

    override func tearDown() {
        L10n.overrideForTesting("ru")
        super.tearDown()
    }

    func testUsageClampsMalformedCountersIndependentlyAndSaturates() {
        XCTAssertEqual(SubscriptionUserInfo(upload: .min, download: 17).usedBytes, 17)
        XCTAssertEqual(SubscriptionUserInfo(upload: .max, download: 1).usedBytes, .max)
        XCTAssertEqual(SubscriptionUserInfo(upload: 3, download: 5).usedBytes, 8)
    }

    private func expiring(in seconds: Int64) -> SubscriptionUserInfo {
        SubscriptionUserInfo(expire: Int64(now.timeIntervalSince1970) + seconds)
    }

    private func level(_ info: SubscriptionUserInfo?) -> SubscriptionAlertState {
        SubscriptionAlertEvaluator.evaluate(info, now: now)
    }

    // MARK: Evaluator

    func testNoInfoOrUnlimitedNeverExpiringHasNoAlerts() {
        XCTAssertTrue(level(nil).isEmpty)
        XCTAssertTrue(level(SubscriptionUserInfo(upload: gb, download: gb, total: 0, expire: 0)).isEmpty)
        XCTAssertTrue(level(SubscriptionUserInfo(download: 999 * gb)).isEmpty)
        XCTAssertNil(level(SubscriptionUserInfo(download: gb, total: 0)).remainingPercent)
    }

    func testExpiryThresholds() {
        XCTAssertNil(level(expiring(in: 7 * day + 1)).expiry)
        XCTAssertEqual(level(expiring(in: 7 * day)).expiry, .within7Days)
        XCTAssertEqual(level(expiring(in: 3 * day + 1)).expiry, .within7Days)
        XCTAssertEqual(level(expiring(in: 3 * day)).expiry, .within3Days)
        XCTAssertEqual(level(expiring(in: day + 1)).expiry, .within3Days)
        XCTAssertEqual(level(expiring(in: day)).expiry, .within1Day)
        XCTAssertEqual(level(expiring(in: 1)).expiry, .within1Day)
        XCTAssertEqual(level(expiring(in: 0)).expiry, .expired)
        XCTAssertEqual(level(expiring(in: -5 * day)).expiry, .expired)
    }

    func testDaysLeftRoundsUp() {
        XCTAssertEqual(level(expiring(in: 2 * day + 1)).daysLeft, 3)
        XCTAssertEqual(level(expiring(in: 2 * day)).daysLeft, 2)
        XCTAssertEqual(level(expiring(in: 60)).daysLeft, 1)
        XCTAssertNil(level(expiring(in: -1)).daysLeft)
    }

    func testTrafficThresholds() {
        func t(_ used: Int64) -> SubscriptionTrafficLevel? {
            level(SubscriptionUserInfo(upload: 0, download: used, total: 100)).traffic
        }
        XCTAssertNil(t(79))
        XCTAssertEqual(t(80), .used80)
        XCTAssertEqual(t(94), .used80)
        XCTAssertEqual(t(95), .used95)
        XCTAssertEqual(t(99), .used95)
        XCTAssertEqual(t(100), .exhausted)
        XCTAssertEqual(t(150), .exhausted)
    }

    func testUploadCountsAndRemainingPercent() {
        let info = SubscriptionUserInfo(upload: 30 * gb, download: 66 * gb, total: 100 * gb)
        let state = level(info)
        XCTAssertEqual(state.traffic, .used95)
        XCTAssertEqual(state.remainingPercent, 4)
        XCTAssertEqual(level(SubscriptionUserInfo(download: 200, total: 100)).remainingPercent, 0)
    }

    func testCriticalMeansExpiredLastDayOrExhausted() {
        XCTAssertFalse(level(expiring(in: 5 * day)).isCritical)
        XCTAssertFalse(level(SubscriptionUserInfo(download: 90, total: 100)).isCritical)
        XCTAssertTrue(level(expiring(in: day)).isCritical)
        XCTAssertTrue(level(expiring(in: -1)).isCritical)
        XCTAssertTrue(level(SubscriptionUserInfo(download: 100, total: 100)).isCritical)
    }

    // MARK: Ledger

    func testFirstSightingAnnouncesCurrentLevelOnce() {
        let info = expiring(in: 2 * day)
        let first = SubscriptionAlertLedger.decide(previous: nil, info: info, now: now)
        XCTAssertEqual(first.newAlerts, [.expiry(.within3Days)])
        let again = SubscriptionAlertLedger.decide(previous: first.record, info: info, now: now.addingTimeInterval(3600))
        XCTAssertTrue(again.newAlerts.isEmpty)
    }

    func testEscalationAnnouncesEachNewThreshold() {
        var record: SubscriptionAlertRecord?
        var announced: [SubscriptionAlertKind] = []
        let expire = Int64(now.timeIntervalSince1970) + 7 * day
        for hoursAhead in [0, 3 * 24, 5 * 24, 6 * 24 + 12, 7 * 24 + 1] {
            let moment = now.addingTimeInterval(TimeInterval(hoursAhead * 3600))
            let r = SubscriptionAlertLedger.decide(previous: record, info: SubscriptionUserInfo(expire: expire), now: moment)
            announced += r.newAlerts
            record = r.record
        }
        // 7d → 4d left (3d? no: >3d) → 2d → 12h → expired
        XCTAssertEqual(announced, [.expiry(.within7Days), .expiry(.within3Days), .expiry(.within1Day), .expiry(.expired)])
    }

    func testTrafficAndExpiryAreIndependent() {
        let info = SubscriptionUserInfo(upload: 0, download: 96, total: 100, expire: Int64(now.timeIntervalSince1970) + day)
        let result = SubscriptionAlertLedger.decide(previous: nil, info: info, now: now)
        XCTAssertEqual(result.newAlerts, [.expiry(.within1Day), .traffic(.used95)])
    }

    func testRenewalResetsThresholds() {
        let soon = SubscriptionUserInfo(expire: Int64(now.timeIntervalSince1970) + 2 * day)
        let first = SubscriptionAlertLedger.decide(previous: nil, info: soon, now: now)
        // Renewed for 3 days less than a week: still in the 7-day zone, but a new date → news again.
        let renewed = SubscriptionUserInfo(expire: Int64(now.timeIntervalSince1970) + 2 * day + 60)
        XCTAssertEqual(SubscriptionAlertLedger.decide(previous: first.record, info: renewed, now: now).newAlerts, [.expiry(.within3Days)])
        // Renewed far ahead: nothing to say, and the record is cleared.
        let far = SubscriptionUserInfo(expire: Int64(now.timeIntervalSince1970) + 30 * day)
        let cleared = SubscriptionAlertLedger.decide(previous: first.record, info: far, now: now)
        XCTAssertTrue(cleared.newAlerts.isEmpty)
        XCTAssertEqual(cleared.record.expiryLevel, 0)
    }

    func testQuotaResetAndTopUpRearm() {
        let used = SubscriptionUserInfo(download: 85, total: 100)
        let first = SubscriptionAlertLedger.decide(previous: nil, info: used, now: now)
        XCTAssertEqual(first.newAlerts, [.traffic(.used80)])
        // Monthly reset, same total: record drops to 0 …
        let reset = SubscriptionAlertLedger.decide(previous: first.record, info: SubscriptionUserInfo(download: 5, total: 100), now: now)
        XCTAssertTrue(reset.newAlerts.isEmpty)
        // … so the next month's 80% is announced again.
        XCTAssertEqual(SubscriptionAlertLedger.decide(previous: reset.record, info: used, now: now).newAlerts, [.traffic(.used80)])
        // A bigger quota (total changed) also re-arms.
        let toppedUp = SubscriptionAlertLedger.decide(previous: first.record, info: SubscriptionUserInfo(download: 85, total: 105), now: now)
        XCTAssertEqual(toppedUp.newAlerts, [.traffic(.used80)])
    }

    // MARK: Notifier

    private func makeDefaults() -> UserDefaults {
        let suite = "SubscriptionAlertsTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    private func sub(_ id: String, name: String = "Test", info: SubscriptionUserInfo?) -> SubscriptionInfo {
        SubscriptionInfo(id: id, name: name, urlHost: "example.com", updatedAt: 1, userInfo: info)
    }

    func testNotifierSendsOncePerThresholdAcrossInstances() {
        let defaults = makeDefaults()
        let subs = [sub("a", name: "Мой VPN", info: expiring(in: 2 * day))]
        var sent: [String] = []
        SubscriptionAlertNotifier(defaults: defaults).process(subscriptions: subs, now: now) { sent.append($0 + " / " + $1) }
        XCTAssertEqual(sent, ["Истекает через 2 дня / Подписка «Мой VPN»"])
        // Fresh instance = app restart: nothing new.
        SubscriptionAlertNotifier(defaults: defaults).process(subscriptions: subs, now: now) { sent.append($0 + " / " + $1) }
        XCTAssertEqual(sent.count, 1)
    }

    func testNotifierRespectsSettingAndKeepsLedgerWhileOff() {
        let defaults = makeDefaults()
        XCTAssertTrue(SubscriptionAlertNotifier.isEnabled(defaults))
        defaults.set(false, forKey: SubscriptionAlertNotifier.enabledKey)
        let subs = [sub("a", info: expiring(in: -10))]
        var sent = 0
        SubscriptionAlertNotifier(defaults: defaults).process(subscriptions: subs, now: now) { _, _ in sent += 1 }
        XCTAssertEqual(sent, 0)
        defaults.set(true, forKey: SubscriptionAlertNotifier.enabledKey)
        SubscriptionAlertNotifier(defaults: defaults).process(subscriptions: subs, now: now) { _, _ in sent += 1 }
        XCTAssertEqual(sent, 1)
    }

    func testNotifierForgetsDeletedSubscriptionsAndNeverLeaksURL() {
        let defaults = makeDefaults()
        let notifier = SubscriptionAlertNotifier(defaults: defaults)
        var messages: [(String, String)] = []
        notifier.process(subscriptions: [sub("a", info: expiring(in: -1))], now: now) { messages.append(($0, $1)) }
        notifier.process(subscriptions: [], now: now) { _, _ in }
        notifier.process(subscriptions: [sub("a", info: expiring(in: -1))], now: now) { messages.append(($0, $1)) }
        XCTAssertEqual(messages.count, 2)
        XCTAssertFalse(messages.contains { $0.1.contains("example.com") || $0.1.contains("http") })
    }

    // MARK: Text

    func testRussianDayPlurals() {
        let cases: [(Int, String)] = [
            (1, "Истекает через 1 день"), (2, "Истекает через 2 дня"), (5, "Истекает через 5 дней"),
            (7, "Истекает через 7 дней"), (11, "Истекает через 11 дней"), (21, "Истекает через 21 день"),
            (22, "Истекает через 22 дня"), (112, "Истекает через 112 дней")
        ]
        for (n, expected) in cases where n > 1 {
            XCTAssertEqual(SubscriptionAlertText.message(forExpiry: .within7Days, daysLeft: n), expected)
        }
        XCTAssertEqual(PluralForm.of(1, language: "ru"), .one)
        XCTAssertEqual(PluralForm.of(21, language: "ru"), .one)
        XCTAssertEqual(PluralForm.of(13, language: "ru"), .many)
        XCTAssertEqual(PluralForm.of(1, language: "en"), .one)
        XCTAssertEqual(PluralForm.of(2, language: "en"), .many)
    }

    func testOtherTexts() {
        XCTAssertEqual(SubscriptionAlertText.message(forExpiry: .expired, daysLeft: nil), "Подписка истекла")
        XCTAssertEqual(SubscriptionAlertText.message(forExpiry: .within1Day, daysLeft: 1), "Истекает менее чем через сутки")
        XCTAssertEqual(SubscriptionAlertText.message(forTraffic: .used95, remainingPercent: 4), "Осталось 4% трафика")
        XCTAssertEqual(SubscriptionAlertText.message(forTraffic: .exhausted, remainingPercent: 0), "Трафик исчерпан")
    }
}
