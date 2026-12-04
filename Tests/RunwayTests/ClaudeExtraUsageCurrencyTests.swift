import Foundation
import XCTest
@testable import Runway

final class ClaudeExtraUsageCurrencyTests: XCTestCase {
    @MainActor
    func testBoundedAndUnboundedEURFormatWithEuroSymbolAndExportEURUnit() throws {
        let boundedResponse = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"extra_usage":{"is_enabled":true,"used_credits":1234,"monthly_limit":5000,"currency":"EUR","decimal_places":2}}"#.utf8)
        )
        let bounded = try ClaudeUsageMapper.mapUsageResponse(boundedResponse, credentials: ClaudeOAuth(subscriptionType: "max"))
        let boundedLine = try XCTUnwrap(bounded.lines.first { $0.label == "Extra usage spent" })

        let claude = ClaudeProvider()
        let extraDescriptor = try XCTUnwrap(claude.widgetDescriptors.first { $0.id == "claude.extra" })
        let defaults = try XCTUnwrap(UserDefaults(testSuiteName: "ClaudeCurrency.\(UUID().uuidString)"))
        let store = WidgetDataStore(registry: .from([claude]), providers: [claude], defaults: defaults)
        store.snapshots["claude"] = ProviderSnapshot.make(
            provider: claude.provider, plan: bounded.plan, lines: bounded.lines, refreshedAt: Date()
        )
        let remainingData = store.data(for: extraDescriptor)
        XCTAssertEqual(remainingData.valueText, "€37.66")
        XCTAssertEqual(remainingData.boundedSubtitle, "€50 limit")
        XCTAssertEqual(remainingData.menuBarValue, "€38")

        store.meterStyle = .used
        let usedData = store.data(for: extraDescriptor)
        XCTAssertEqual(usedData.valueText, "€12.34")
        XCTAssertEqual(usedData.menuBarValue, "€12")

        let unboundedResponse = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"extra_usage":{"is_enabled":true,"used_credits":1500,"currency":"EUR","decimal_places":2}}"#.utf8)
        )
        let unbounded = try ClaudeUsageMapper.mapUsageResponse(unboundedResponse, credentials: ClaudeOAuth(subscriptionType: "max"))
        let unboundedLine = try XCTUnwrap(unbounded.lines.first { $0.label == "Extra usage spent" })
        store.snapshots["claude"] = ProviderSnapshot.make(
            provider: claude.provider, plan: unbounded.plan, lines: unbounded.lines, refreshedAt: Date()
        )
        XCTAssertEqual(store.data(for: extraDescriptor).unboundedDetail, "€15.00 spent")

        // LocalLimitsAPI exports lowercase ISO currency code for both bounded and unbounded lines.
        let now = Date()
        for line in [boundedLine, unboundedLine] {
            let snapshot = ProviderSnapshot.make(
                provider: claude.provider, plan: "Max", lines: [line], refreshedAt: now
            )
            let state = LocalUsageAPI.State(
                enabledOrderedIDs: ["claude"],
                knownIDs: ["claude"],
                snapshots: ["claude": snapshot],
                limitDescriptors: ["claude": [extraDescriptor]],
                generatedAt: now
            )
            let response = LocalUsageAPI.respond(method: "GET", path: "/v1/limits", state: state)
            let root = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(response.body)) as? [String: Any])
            let providerJSON = try XCTUnwrap((root["providers"] as? [String: Any])?["claude"] as? [String: Any])
            let resources = try XCTUnwrap(providerJSON["resources"] as? [String: Any])
            let extra = try XCTUnwrap(resources["extraUsage"] as? [String: Any])
            XCTAssertEqual(extra["unit"] as? String, "eur")
        }
    }

    @MainActor
    func testRespectsZeroDecimalPlacesForZeroDecimalCurrencies() throws {
        let response = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"extra_usage":{"is_enabled":true,"used_credits":1500,"monthly_limit":5000,"currency":"JPY","decimal_places":0}}"#.utf8)
        )
        let mapped = try ClaudeUsageMapper.mapUsageResponse(response, credentials: ClaudeOAuth(subscriptionType: "max"))
        guard case .progress(_, let used, let limit, let format, _, _, _) =
            mapped.lines.first(where: { $0.label == "Extra usage spent" }) else {
            return XCTFail("Expected bounded Extra usage spent line")
        }
        XCTAssertEqual(used, 1500)
        XCTAssertEqual(limit, 5000)
        XCTAssertEqual(format, .currency(code: "JPY"))

        let claude = ClaudeProvider()
        let extraDescriptor = try XCTUnwrap(claude.widgetDescriptors.first { $0.id == "claude.extra" })
        let defaults = try XCTUnwrap(UserDefaults(testSuiteName: "ClaudeCurrencyJPY.\(UUID().uuidString)"))
        let store = WidgetDataStore(registry: .from([claude]), providers: [claude], defaults: defaults)
        store.snapshots["claude"] = ProviderSnapshot.make(
            provider: claude.provider, plan: mapped.plan, lines: mapped.lines, refreshedAt: Date()
        )
        let data = store.data(for: extraDescriptor)
        XCTAssertEqual(data.valueText, "¥3,500")
        XCTAssertEqual(data.boundedSubtitle, "¥5,000 limit")

        let unboundedResponse = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data(#"{"extra_usage":{"is_enabled":true,"used_credits":500,"currency":"JPY","decimal_places":0}}"#.utf8)
        )
        let unbounded = try ClaudeUsageMapper.mapUsageResponse(unboundedResponse, credentials: ClaudeOAuth(subscriptionType: "max"))
        store.snapshots["claude"] = ProviderSnapshot.make(
            provider: claude.provider, plan: unbounded.plan, lines: unbounded.lines, refreshedAt: Date()
        )
        XCTAssertEqual(store.data(for: extraDescriptor).unboundedDetail, "¥500 spent")
    }
}
