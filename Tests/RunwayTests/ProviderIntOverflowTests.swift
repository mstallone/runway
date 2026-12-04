import Foundation
import XCTest
@testable import Runway

final class ProviderIntOverflowTests: XCTestCase {
    func testProviderParseIntRejectsOutOfRangeDoubles() {
        XCTAssertNil(ProviderParse.int(1e300))
        XCTAssertNil(ProviderParse.int(-1e300))
        XCTAssertNil(ProviderParse.int(0x1p63))
        XCTAssertNil(ProviderParse.int(.infinity))
        XCTAssertNil(ProviderParse.int(.nan))
        XCTAssertEqual(ProviderParse.int(42.9), 42)
        XCTAssertEqual(ProviderParse.int(-0x1p63), Int.min)
    }

    func testCompactDurationClampsHugeSpanInsteadOfTrapping() {
        XCTAssertNotNil(Formatters.compactDuration(1e300))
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
        XCTAssertFalse(mapped.lines.isEmpty)
    }
}
