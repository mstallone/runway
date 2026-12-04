import Foundation
import XCTest
@testable import Runway

final class CursorUnifiedAccountTests: XCTestCase {
    func testUnifiedAccountMapsComplatCreditsSingleTotalAndAdditionalUsage() throws {
        let usage: [String: Any] = [
            "enabled": true,
            "billingCycleStart": 1_790_000_000_000.0,
            "billingCycleEnd": 1_790_604_800_000.0,
            "planUsage": [
                "limit": 2000,
                "totalPercentUsed": 42,
                "autoPercentUsed": 10,
                "apiPercentUsed": 20
            ]
        ]
        let unified = CursorUnifiedBilling(
            creditBalance: ["usdRemainingCents": 581_149],
            usageStatus: [
                "availability": "available",
                "monthlyUsage": [
                    "usedCents": 12_500,
                    "limitCents": 50_000,
                    "periodStart": "2026-11-01T00:00:00.000Z",
                    "resetsAt": "2026-12-01T00:00:00.000Z"
                ]
            ]
        )

        let mapped = try CursorUsageMapper.mapUsage(
            usage: usage,
            planName: "Ultra",
            creditGrants: nil,
            stripeBalanceCents: 0,
            unified: unified
        )

        XCTAssertEqual(mapped.plan, "Ultra")
        // Unified accounts collapse to Total usage only (no separate Cursor Models / Other Models).
        XCTAssertNil(mapped.lines.first { $0.label == "Cursor Models" })
        XCTAssertNil(mapped.lines.first { $0.label == "Other Models" })

        guard case .values(_, let credits, _, _, _, _)? = mapped.lines.first(where: { $0.label == "Credits" }) else {
            return XCTFail("Missing Credits line")
        }
        XCTAssertEqual(try XCTUnwrap(credits.first?.number), 5811.49, accuracy: 0.0001)

        guard case .progress(_, let used, let limit, let format, _, _, _)? =
            mapped.lines.first(where: { $0.label == "On-demand" }) else {
            return XCTFail("Missing On-demand progress line")
        }
        XCTAssertEqual(used, 125, accuracy: 0.0001)
        XCTAssertEqual(limit, 500, accuracy: 0.0001)
        XCTAssertEqual(format, .dollars)
    }

    func testUnifiedAccountOmitsAdditionalUsageWhenDisabledOrZeroLimit() throws {
        let usage: [String: Any] = [
            "enabled": true,
            "planUsage": ["limit": 2000, "totalPercentUsed": 10]
        ]
        for monthly: [String: Any] in [
            ["additionalUsageOff": true, "usedCents": 100, "limitCents": 5000],
            ["usedCents": 0, "limitCents": 0]
        ] {
            let mapped = try CursorUsageMapper.mapUsage(
                usage: usage,
                planName: "Pro",
                creditGrants: nil,
                stripeBalanceCents: 0,
                unified: CursorUnifiedBilling(
                    creditBalance: [:],
                    usageStatus: ["availability": "available", "monthlyUsage": monthly]
                )
            )
            XCTAssertNil(mapped.lines.first { $0.label == "On-demand" })
        }
    }
}
