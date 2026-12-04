import XCTest
@testable import Runway

final class CursorTeamPoolTests: XCTestCase {
    func testReportedStandardSeatUsesStructuredTotalInsteadOfLegacyTwentyDollars() throws {
        let mapped = try map([
            "totalSpend": 1022, "includedSpend": 1022, "remaining": 978, "limit": 2000,
            "autoPercentUsed": 2.6476190476190475, "apiPercentUsed": 11.65, "totalPercentUsed": 4.088
        ])
        assertPercent(mapped, "Total usage", 4.088)
        assertPercent(mapped, "Cursor models", 2.6476190476190475)
        assertPercent(mapped, "Other models", 11.65)
    }

    func testPremiumSeatWithoutTotalDoesNotInventDollarOrPercentageTotal() throws {
        let mapped = try map([
            "limit": 2000, "totalSpend": 666,
            "autoPercentUsed": 0.3728571428571429, "apiPercentUsed": 2.025
        ])
        XCTAssertNil(mapped.lines.first { $0.label == "Total usage" })
        assertPercent(mapped, "Cursor models", 0.3728571428571429)
        assertPercent(mapped, "Other models", 2.025)
    }

    func testPoolsWithoutLimitDoNotTriggerRequestFallback() throws {
        let usage: [String: Any] = [
            "enabled": true,
            "planUsage": ["autoPercentUsed": 3, "apiPercentUsed": 0],
            "spendLimitUsage": ["limitType": "team"]
        ]
        for name: String? in ["Team", "Enterprise", nil] {
            XCTAssertFalse(CursorUsageMapper.shouldUseRequestBasedFallback(
                usage: usage, planName: name, planInfoUnavailable: name == nil
            ).shouldFallback)
        }
        XCTAssertFalse(CursorPlanUsageFacts(usage: usage, planName: nil).shouldTryGenericRequestFallback)
        let mapped = try CursorUsageMapper.mapUsage(
            usage: usage, planName: nil, creditGrants: nil, stripeBalanceCents: 0
        )
        assertPercent(mapped, "Cursor models", 3)
        assertPercent(mapped, "Other models", 0)
    }

    func testTeamNameAloneWithPoolsAndNoLimitUsesThePools() throws {
        // The plan lookup says Team but the payload carries no spend-limit metadata.
        let usage: [String: Any] = [
            "enabled": true,
            "planUsage": ["autoPercentUsed": 4, "apiPercentUsed": 9]
        ]
        XCTAssertFalse(CursorUsageMapper.shouldUseRequestBasedFallback(
            usage: usage, planName: "Team", planInfoUnavailable: false
        ).shouldFallback)
        XCTAssertFalse(CursorPlanUsageFacts(usage: usage, planName: "Team").shouldTryGenericRequestFallback)
        let mapped = try CursorUsageMapper.mapUsage(
            usage: usage, planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
        XCTAssertNil(mapped.lines.first { $0.label == "Total usage" })
        assertPercent(mapped, "Cursor models", 4)
        assertPercent(mapped, "Other models", 9)
    }

    func testZeroPoolsWithoutLimitStillUseRequestFallback() {
        // Two zeros say nothing about the account, so a team payload with no limit keeps the
        // request-based path that reports real numbers.
        let usage: [String: Any] = [
            "enabled": true,
            "planUsage": ["autoPercentUsed": 0, "apiPercentUsed": 0],
            "spendLimitUsage": ["limitType": "team"]
        ]
        XCTAssertTrue(CursorUsageMapper.shouldUseRequestBasedFallback(
            usage: usage, planName: "Team", planInfoUnavailable: false
        ).shouldFallback)
        XCTAssertTrue(CursorPlanUsageFacts(usage: usage, planName: nil).shouldTryGenericRequestFallback)
    }

    func testLegacyPoolAtZeroSpendKeepsDollarMeter() throws {
        // The start of a billing cycle must not flip a dollar-pool team to a percent meter.
        let mapped = try map([
            "limit": 500_000, "totalSpend": 0,
            "autoPercentUsed": 0, "apiPercentUsed": 0, "totalPercentUsed": 0
        ])
        guard case .progress(_, let used, let limit, let format, _, _, _) =
            mapped.lines.first(where: { $0.label == "Total usage" }) else {
            return XCTFail("Missing legacy total")
        }
        XCTAssertEqual(used, 0)
        XCTAssertEqual(limit, 5000)
        XCTAssertEqual(format, .dollars)
    }

    func testNonTeamPoolsWithoutLimitAreNotTreatedAsUsablePlanData() {
        // Only the team branch can render a pools-only payload. Any other account keeps the
        // fallbacks and the missing-limit error instead of a made-up 0% total.
        let usage: [String: Any] = [
            "enabled": true,
            "planUsage": ["autoPercentUsed": 30, "apiPercentUsed": 50]
        ]
        XCTAssertTrue(CursorPlanUsageFacts(usage: usage, planName: nil).shouldTryGenericRequestFallback)
        XCTAssertTrue(CursorUsageMapper.shouldUseRequestBasedFallback(
            usage: usage, planName: "Enterprise", planInfoUnavailable: false
        ).shouldFallback)
        XCTAssertThrowsError(try CursorUsageMapper.mapUsage(
            usage: usage, planName: "Pro", creditGrants: nil, stripeBalanceCents: 0
        )) { error in
            XCTAssertEqual(error as? CursorUsageError, .totalUsageLimitMissing)
        }
    }

    func testLegacyFiveThousandDollarPoolWithZeroPlaceholdersKeepsDollarMeter() throws {
        let mapped = try map([
            "limit": 500_000, "totalSpend": 234_500,
            "autoPercentUsed": 0, "apiPercentUsed": 0, "totalPercentUsed": 0
        ])
        guard case .progress(_, let used, let limit, let format, _, _, _) =
            mapped.lines.first(where: { $0.label == "Total usage" }) else {
            return XCTFail("Missing legacy total")
        }
        XCTAssertEqual(used, 2345)
        XCTAssertEqual(limit, 5000)
        XCTAssertEqual(format, .dollars)
    }

    func testIncompleteOrMalformedPoolsKeepLegacyFallback() throws {
        for pools: [String: Any] in [
            ["autoPercentUsed": 1],
            ["autoPercentUsed": true, "apiPercentUsed": 2],
            ["autoPercentUsed": -1, "apiPercentUsed": 2],
            ["autoPercentUsed": Double.infinity, "apiPercentUsed": 2]
        ] {
            let plan = pools.merging(["limit": 500_000, "totalSpend": 234_500]) { first, _ in first }
            let mapped = try map(plan)
            guard case .progress(_, _, _, let format, _, _, _) =
                mapped.lines.first(where: { $0.label == "Total usage" }) else {
                return XCTFail("Missing legacy total")
            }
            XCTAssertEqual(format, .dollars)
        }
    }

    func testTeamNameAloneRecognizesPoolsAndPreservesExtraUsageAndCredits() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "planUsage": ["limit": 2000, "autoPercentUsed": 0, "apiPercentUsed": 12],
                "spendLimitUsage": ["individualLimit": 5000, "individualRemaining": 4000]
            ],
            planName: " Team ", creditGrants: nil, stripeBalanceCents: 1000
        )
        XCTAssertNil(mapped.lines.first { $0.label == "Total usage" })
        XCTAssertNotNil(mapped.lines.first { $0.label == "On-demand" })
        XCTAssertNotNil(mapped.lines.first { $0.label == "Credits" })
    }

    func testPersonalCapReadsPersonalSpendAndIgnoresPooledSpend() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "planUsage": ["limit": 2000, "autoPercentUsed": 5, "apiPercentUsed": 10, "totalPercentUsed": 7],
                "spendLimitUsage": [
                    "limitType": "team",
                    "individualLimit": 10_000,
                    "individualUsed": 0,
                    "individualRemaining": 10_000,
                    "pooledLimit": 50_000,
                    "pooledUsed": 12_000,
                    "pooledRemaining": 38_000
                ]
            ],
            planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
        guard case .progress(_, let used, let limit, _, _, _, _) =
            mapped.lines.first(where: { $0.label == "On-demand" }) else {
            return XCTFail("Missing On-demand progress line")
        }
        XCTAssertEqual(used, 0, accuracy: 0.0001)
        XCTAssertEqual(limit, 100, accuracy: 0.0001)
    }

    func testTeamPoolLimitReadsPooledSpendAndIgnoresPersonalSpend() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "planUsage": ["limit": 2000, "autoPercentUsed": 5, "apiPercentUsed": 10, "totalPercentUsed": 7],
                "spendLimitUsage": [
                    "limitType": "team",
                    "individualUsed": 500,
                    "pooledLimit": 50_000,
                    "pooledUsed": 12_000,
                    "pooledRemaining": 38_000
                ]
            ],
            planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
        guard case .progress(_, let used, let limit, _, _, _, _) =
            mapped.lines.first(where: { $0.label == "On-demand" }) else {
            return XCTFail("Missing On-demand progress line")
        }
        XCTAssertEqual(used, 120, accuracy: 0.0001)
        XCTAssertEqual(limit, 500, accuracy: 0.0001)
    }

    func testExplicitZeroPersonalCapDoesNotFallBackToTeamPool() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "planUsage": ["limit": 2000, "autoPercentUsed": 5, "apiPercentUsed": 10, "totalPercentUsed": 7],
                "spendLimitUsage": [
                    "limitType": "team",
                    "individualLimit": 0,
                    "individualUsed": 0,
                    "pooledLimit": 50_000,
                    "pooledUsed": 12_000
                ]
            ],
            planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
        XCTAssertNil(mapped.lines.first(where: { $0.label == "On-demand" }))
    }

    func testMissingRemainingFieldDefaultsToZeroSpendInsteadOfFullLimit() throws {
        let mapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "planUsage": ["limit": 2000, "autoPercentUsed": 5, "apiPercentUsed": 10, "totalPercentUsed": 7],
                "spendLimitUsage": [
                    "limitType": "team",
                    "pooledLimit": 50_000
                ]
            ],
            planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
        guard case .progress(_, let used, let limit, _, _, _, _) =
            mapped.lines.first(where: { $0.label == "On-demand" }) else {
            return XCTFail("Missing On-demand progress line")
        }
        XCTAssertEqual(used, 0, accuracy: 0.0001)
        XCTAssertEqual(limit, 500, accuracy: 0.0001)
    }

    @MainActor
    func testTeamPoolOnDemandRowIsTitledTeamSpendAndPersonalLimitStaysExtraUsage() throws {
        let teamMapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "planUsage": ["limit": 2000, "autoPercentUsed": 5, "apiPercentUsed": 10, "totalPercentUsed": 7],
                "spendLimitUsage": ["limitType": "team", "pooledLimit": 50_000, "pooledUsed": 12_000]
            ],
            planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
        XCTAssertEqual(teamMapped.lineTitles["On-demand"], "Team Spend")

        let personalMapped = try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true,
                "planUsage": ["limit": 2000, "autoPercentUsed": 5, "apiPercentUsed": 10, "totalPercentUsed": 7],
                "spendLimitUsage": ["limitType": "team", "individualLimit": 10_000, "individualUsed": 2000]
            ],
            planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
        XCTAssertNil(personalMapped.lineTitles["On-demand"])

        let cursor = CursorProvider()
        let descriptor = try XCTUnwrap(cursor.widgetDescriptors.first { $0.id == "cursor.onDemand" })
        let defaults = try XCTUnwrap(UserDefaults(testSuiteName: "CursorTeamPoolTests.\(UUID().uuidString)"))
        let store = WidgetDataStore(registry: .from([cursor]), providers: [cursor], defaults: defaults)
        store.snapshots["cursor"] = ProviderSnapshot.make(
            provider: cursor.provider,
            plan: teamMapped.plan,
            lines: teamMapped.lines,
            lineTitles: teamMapped.lineTitles,
            refreshedAt: Date()
        )
        XCTAssertEqual(store.data(for: descriptor).title, "Team Spend")
    }

    private func map(_ plan: [String: Any]) throws -> CursorMappedUsage {
        try CursorUsageMapper.mapUsage(
            usage: [
                "enabled": true, "planUsage": plan,
                "billingCycleStart": 1_770_000_000_000, "billingCycleEnd": 1_772_592_000_000,
                "spendLimitUsage": ["limitType": "team", "pooledUsed": 0]
            ],
            planName: "Team", creditGrants: nil, stripeBalanceCents: 0
        )
    }

    private func assertPercent(_ mapped: CursorMappedUsage, _ label: String, _ expected: Double,
                               file: StaticString = #filePath, line: UInt = #line) {
        guard case .progress(_, let used, let limit, let format, _, _, _) =
            mapped.lines.first(where: { $0.label == label }) else {
            return XCTFail("Missing \(label)", file: file, line: line)
        }
        XCTAssertEqual(used, expected, accuracy: 0.000001, file: file, line: line)
        XCTAssertEqual(limit, 100, file: file, line: line)
        XCTAssertEqual(format, .percent, file: file, line: line)
    }
}
