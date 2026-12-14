import XCTest
@testable import RunwayIOSSyncWire

@MainActor
final class IOSDashboardCacheTests: XCTestCase {
    private let account = Data([1])
    private let payload = UsageSyncReader.Payload(
        name: "device",
        history: Data("""
        {"schema":"runway.history.v2","deviceID":"mac","deviceName":"Studio","updatedAt":"2026-12-12T12:00:00Z",
         "providers":{"codex":{"series":{"daily":[{"date":"2026-12-12","totalTokens":42}]}}}}
        """.utf8),
        snapshot: Data("""
        {"schema":"runway.snapshot.v1","deviceID":"mac","deviceName":"Studio","updatedAt":"2026-12-12T12:00:00Z",
         "snapshots":{},"providerErrors":{}}
        """.utf8)
    )

    func testRelaunchRestoresDevicesAndRecomputesTodayAfterMidnight() async throws {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let formatter = UsageSyncReader.dayKeyFormatter()
        let saved = try XCTUnwrap(formatter.date(from: "2026-12-12"))
        let nextDay = try XCTUnwrap(formatter.date(from: "2026-12-13"))
        await DashboardCache(url: url).save([payload], account: account, fetchedAt: saved)
        let restored = await DashboardCache(url: url).load(account: account, now: nextDay)
        let (result, date) = try XCTUnwrap(restored)
        XCTAssertEqual(date, saved)
        XCTAssertEqual(result.devices.first?.snapshot.deviceName, "Studio")
        XCTAssertNil(result.combined.today)
        XCTAssertEqual(result.combined.yesterday?.tokens, 42)
        XCTAssertNil(result.unreadableNotice)
    }

    func testOpenDashboardRollsForwardWithoutAnotherFetch() throws {
        let formatter = UsageSyncReader.dayKeyFormatter()
        let day = try XCTUnwrap(formatter.date(from: "2026-12-12"))
        var usage = UsageSyncReader().apply([payload], now: day).combined
        XCTAssertEqual(usage.today?.tokens, 42)
        usage.reanchor(to: try XCTUnwrap(formatter.date(from: "2026-12-13")))
        XCTAssertNil(usage.today)
        XCTAssertEqual(usage.yesterday?.tokens, 42)
        usage.reanchor(to: try XCTUnwrap(formatter.date(from: "2027-01-12")))
        XCTAssertNil(usage.yesterday)
        XCTAssertFalse(usage.hasData)
    }

    func testUnknownOrChangedAccountAndEmptySyncDiscardPriorDashboard() async {
        let url = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let cache = DashboardCache(url: url)
        for other in [nil, Data([2])] {
            await cache.save([payload], account: account, fetchedAt: Date())
            let result = await cache.load(account: other)
            XCTAssertNil(result)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        await cache.save([payload], account: account, fetchedAt: Date())
        await cache.save([], account: account, fetchedAt: Date())
        let empty = await cache.load(account: account)
        XCTAssertNil(empty)
    }
}
