import Foundation
import XCTest
@testable import Runway

final class ProviderIntOverflowTests: XCTestCase {
    func testCompactDurationClampsHugeSpanInsteadOfTrapping() {
        XCTAssertEqual(Formatters.compactDuration(1e300), "17791998527883y 5mo")
    }

    func testResetCountOnlyReadsRepresentableResetValues() {
        var data = WidgetData(title: "Balance", icon: .providerMark("openrouter"), kind: .dollars, used: 0)
        data.values = [MetricValue(number: 1e30, kind: .dollars)]
        XCTAssertEqual(data.resetCreditCount, 0)

        data = WidgetData(title: "Resets", icon: .providerMark("codex"), kind: .count, used: 0)
        data.values = [MetricValue(number: 2, kind: .count)]
        XCTAssertEqual(data.resetCreditCount, 0)
        data.showsResetExpiries = true
        XCTAssertEqual(data.resetCreditCount, 2)
        data.values[0].number = 1e30
        XCTAssertEqual(data.resetCreditCount, 0)
    }

    func testCodexRejectsOversizedCreditsAndResetCount() throws {
        let response = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data("""
            {
              "plan_type": "pro",
              "credits": { "balance": 1e300 },
              "rate_limit_reset_credits": { "available_count": 1e300 }
            }
            """.utf8)
        )
        let mapped = try CodexUsageMapper.mapUsageResponse(response)
        XCTAssertNil(mapped.lines.first { $0.label == "Credits" })
        XCTAssertNil(mapped.lines.first { $0.label == "Rate Limit Resets" })
    }

    func testCodexHugeNegativeBalanceClampsToZeroCredits() throws {
        let response = HTTPResponse(
            statusCode: 200,
            headers: [:],
            body: Data("""
            {
              "plan_type": "pro",
              "credits": { "balance": -1e300 }
            }
            """.utf8)
        )
        let mapped = try CodexUsageMapper.mapUsageResponse(response)
        guard case .values(_, let values, _, _, _, _)? = mapped.lines.first(where: { $0.label == "Credits" }) else {
            return XCTFail("Expected Credits .values line clamped to zero")
        }
        XCTAssertEqual(values, CodexUsageMapper.creditValues(remaining: 0))
        var data = WidgetData(title: "Extra Usage", icon: .providerMark("codex"), kind: .dollars, used: 0, limit: nil)
        data.values = values
        XCTAssertEqual(data.unboundedDetail, "$0.00 · 0 credits")
    }

    func testCursorFallsBackToDefaultBillingPeriodOnOversizedCycleDiff() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "billingCycleStart": 0,
                "billingCycleEnd": 1e300,
                "planUsage": ["limit": 2000, "totalSpend": 500]
            ],
            planName: "Pro",
            creditGrants: nil,
            stripeBalanceCents: 0
        )
        guard case .progress(_, _, _, _, _, let periodMs, _) =
            mapped.lines.first(where: { $0.label == "Total usage" }) else {
            return XCTFail("Expected Total usage progress line")
        }
        XCTAssertEqual(periodMs, CursorUsageMapper.billingPeriodMs)
    }

    func testKimiRejectsBoundaryWindowDurationAtTwoToTheSixtyThird() throws {
        let boundarySeconds = Double(Int.max) / 1_000
        let body = Data("""
        {
          "limits": [
            {
              "detail": { "used": 1, "limit": 100 },
              "window": { "duration": \(boundarySeconds), "timeUnit": "TIME_UNIT_SECOND" }
            }
          ]
        }
        """.utf8)
        let mapped = try KimiUsageMapper.map(body)
        guard case .progress(_, _, _, _, _, let periodMs, _) =
            mapped.lines.first(where: { $0.label == "Weekly Usage" }) else {
            return XCTFail("Expected Weekly Usage progress line")
        }
        XCTAssertEqual(periodMs, MetricPeriod.weekMs)
    }
}
