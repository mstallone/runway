import XCTest
@testable import Runway

@MainActor
final class UseItOrLoseItNotificationTests: XCTestCase {
    private let day: TimeInterval = 24 * 60 * 60
    private let reset = Date(timeIntervalSince1970: 1_800_000_000)

    func testPredicateBoundaries() {
        let atLead = reset.addingTimeInterval(-day)
        XCTAssertTrue(PaceNotificationLogic.isUnusedNearReset(weekly(used: 49), now: atLead))
        XCTAssertFalse(
            PaceNotificationLogic.isUnusedNearReset(weekly(used: 49), now: atLead.addingTimeInterval(-1)),
            "more than 24 hours before reset"
        )
        XCTAssertFalse(
            PaceNotificationLogic.isUnusedNearReset(weekly(used: 50), now: atLead),
            "exactly 50% remaining is not over 50%"
        )
        XCTAssertFalse(
            PaceNotificationLogic.isUnusedNearReset(weekly(used: 49), now: reset),
            "already reset"
        )
        var noData = weekly(used: 10)
        noData.hasData = false
        XCTAssertFalse(PaceNotificationLogic.isUnusedNearReset(noData, now: atLead))
    }

    func testSkipsShortWindowsAndDollarSpendCaps() {
        let soon = reset.addingTimeInterval(-3600)
        XCTAssertFalse(PaceNotificationLogic.isUnusedNearReset(weekly(used: 10, periodMs: MetricPeriod.sessionMs), now: soon))
        XCTAssertFalse(PaceNotificationLogic.isUnusedNearReset(weekly(used: 10, periodMs: MetricPeriod.dayMs), now: soon))
        XCTAssertFalse(PaceNotificationLogic.isUnusedNearReset(weekly(used: 10, periodMs: nil), now: soon))
        XCTAssertTrue(PaceNotificationLogic.isUnusedNearReset(weekly(used: 10, periodMs: MetricPeriod.monthMs), now: soon))

        var dollarCap = WidgetData(title: "Key Limit", icon: .providerMark("openrouter"), kind: .dollars, used: 20, limit: 100)
        dollarCap.resetsAt = reset
        dollarCap.periodDurationMs = MetricPeriod.monthMs
        XCTAssertFalse(PaceNotificationLogic.isUnusedNearReset(dollarCap, now: soon))

        var unbounded = WidgetData(title: "Balance", icon: .providerMark("openrouter"), kind: .count, used: 10, limit: nil)
        unbounded.resetsAt = reset
        unbounded.periodDurationMs = MetricPeriod.weekMs
        XCTAssertFalse(PaceNotificationLogic.isUnusedNearReset(unbounded, now: soon))
    }

    func testFiresOncePerWindowAndReArmsOnNextWindow() async {
        let evaluator = QuotaNotificationEvaluator()
        var posts: [(idPrefix: String, title: String, subtitle: String, body: String)] = []
        let toggles = PaceNotificationToggles(underTenPercent: false, healthyToClose: false, closeToRunningOut: false, useItOrLoseIt: true)
        let start = reset.addingTimeInterval(-3 * day)

        await evaluate(evaluator, weekly(used: 20), toggles: toggles, at: start) { id, title, sub, body in
            posts.append((id, title, sub, body))
            return true
        }
        XCTAssertTrue(posts.isEmpty, "more than 24 hours before reset")

        await evaluate(evaluator, weekly(used: 20), toggles: toggles, at: reset.addingTimeInterval(-day)) { id, title, sub, body in
            posts.append((id, title, sub, body))
            return true
        }
        XCTAssertEqual(posts.count, 1)
        XCTAssertEqual(posts[0].idPrefix, "claude.useItOrLoseIt")
        XCTAssertEqual(posts[0].title, "Use It or Lose It")
        XCTAssertEqual(posts[0].subtitle, "Claude Weekly")
        XCTAssertEqual(posts[0].body, "Over 50% left, resets in under 24 hours.")

        await evaluate(evaluator, weekly(used: 30), toggles: toggles, at: reset.addingTimeInterval(-3600)) { id, title, sub, body in
            posts.append((id, title, sub, body))
            return true
        }
        XCTAssertEqual(posts.count, 1, "fires at most once per reset window")

        let nextReset = reset.addingTimeInterval(7 * day)
        await evaluate(evaluator, weekly(used: 0, resetsAt: nextReset), toggles: toggles, at: reset.addingTimeInterval(60)) { id, title, sub, body in
            posts.append((id, title, sub, body))
            return true
        }
        XCTAssertEqual(posts.count, 1)

        await evaluate(evaluator, weekly(used: 40, resetsAt: nextReset), toggles: toggles, at: nextReset.addingTimeInterval(-3600)) { id, title, sub, body in
            posts.append((id, title, sub, body))
            return true
        }
        XCTAssertEqual(posts.count, 2, "re-arms in the next reset window")
    }

    func testColdStartInsideLastDayPrimesWithoutFiring() async {
        let evaluator = QuotaNotificationEvaluator()
        var posts = 0
        let toggles = PaceNotificationToggles(underTenPercent: false, healthyToClose: false, closeToRunningOut: false, useItOrLoseIt: true)

        await evaluate(evaluator, weekly(used: 20), toggles: toggles, at: reset.addingTimeInterval(-3600)) { _, _, _, _ in
            posts += 1
            return true
        }
        await evaluate(evaluator, weekly(used: 20), toggles: toggles, at: reset.addingTimeInterval(-1800)) { _, _, _, _ in
            posts += 1
            return true
        }
        XCTAssertEqual(posts, 0)
    }

    func testFailedDeliveryRetriesWithoutMarkingFired() async {
        let evaluator = QuotaNotificationEvaluator()
        let toggles = PaceNotificationToggles(underTenPercent: false, healthyToClose: false, closeToRunningOut: false, useItOrLoseIt: true)
        let start = reset.addingTimeInterval(-3 * day)
        await evaluate(evaluator, weekly(used: 20), toggles: toggles, at: start) { _, _, _, _ in true }

        var attempts = 0
        await evaluate(evaluator, weekly(used: 20), toggles: toggles, at: reset.addingTimeInterval(-3600)) { _, _, _, _ in
            attempts += 1
            return false
        }
        await evaluate(evaluator, weekly(used: 20), toggles: toggles, at: reset.addingTimeInterval(-1800)) { _, _, _, _ in
            attempts += 1
            return true
        }
        await evaluate(evaluator, weekly(used: 20), toggles: toggles, at: reset.addingTimeInterval(-900)) { _, _, _, _ in
            attempts += 1
            return true
        }
        XCTAssertEqual(attempts, 2, "failed delivery retries once, then stops after success")
    }

    func testNotificationSettingsStorePersistsUseItOrLoseItAndDrivesAnyEnabled() {
        let suite = "RunwayTests.UseItOrLoseIt.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let store = NotificationSettingsStore(defaults: defaults)
        XCTAssertFalse(store.useItOrLoseIt)
        XCTAssertFalse(store.anyEnabled)

        store.useItOrLoseIt = true
        XCTAssertTrue(store.anyEnabled)
        XCTAssertTrue(store.toggles.useItOrLoseIt)
        XCTAssertTrue(store.toggles.anyEnabled)

        let reloaded = NotificationSettingsStore(defaults: defaults)
        XCTAssertTrue(reloaded.useItOrLoseIt)
        XCTAssertTrue(reloaded.anyEnabled)
    }

    private func weekly(used: Double, periodMs: Int? = MetricPeriod.weekMs, resetsAt: Date? = nil) -> WidgetData {
        var data = WidgetData(title: "Weekly", icon: .providerMark("claude"), kind: .percent, used: used, limit: 100)
        data.resetsAt = resetsAt ?? reset
        data.periodDurationMs = periodMs
        return data
    }

    private func evaluate(
        _ evaluator: QuotaNotificationEvaluator,
        _ data: WidgetData,
        toggles: PaceNotificationToggles,
        at now: Date,
        post: @MainActor (String, String, String, String) async -> Bool
    ) async {
        await evaluator.evaluate(
            metrics: [.init(key: "claude.weekly", providerID: "claude", data: data)],
            toggles: toggles,
            now: now,
            providerName: { _ in "Claude" },
            post: post
        )
    }
}
