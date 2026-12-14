import XCTest
@testable import Runway
@testable import RunwayIOSSyncWire

/// End-to-end wire contract tests: encodes real macOS `DeviceSnapshotDocument` payloads and decodes
/// them through the real iOS `SyncWire` types so Mac schema additions can never silently break iOS.
final class IOSSyncWireContractTests: XCTestCase {
    func testPercentagesMatchMacRoundingAndBounds() {
        let format = ProgressFormatWire(kind: .percent)
        for remaining in [14.5, 28.5, 57.5, -1, 105] {
            let expected = MetricFormatter.number(remaining, kind: .percent, style: .row)
            let provider = ProviderSnapshotWire(
                providerID: "codex", displayName: "Codex", refreshedAt: Date(),
                lines: [.progress(label: "Weekly", used: 100 - remaining, limit: 100,
                                  format: format, resetsAt: nil, periodDurationMs: nil)]
            )
            XCTAssertEqual(provider.weeklyRemainingPercent, expected)
            XCTAssertEqual(UsageFormat.remaining(remaining, limit: 100, format: format), expected + " left")
            XCTAssertEqual(UsageFormat.value(.init(number: remaining, kind: .percent, estimated: false)), expected)
        }
        XCTAssertEqual(UsageFormat.remaining(1, limit: 4, format: format), "25% left")
        XCTAssertEqual(UsageFormat.remaining(1, limit: 0, format: format), "0% left")
    }

    func testCountLabelsFollowTheDisplayedNumber() {
        func count(_ number: Double, _ label: String) -> String {
            UsageFormat.value(MetricValueWire(number: number, kind: .count, label: label, estimated: false))
        }
        XCTAssertEqual(count(1, "tokens"), "1 token")
        XCTAssertEqual(count(1.001, "credits"), "1 credit")
        XCTAssertEqual(count(2, "tokens"), "2 tokens")
        XCTAssertEqual(count(1, "USD"), "1 USD")
    }

    func testMacSnapshotWithNonUSDCurrencyAndLineTitlesDecodesOnIOS() throws {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let claude = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            plan: "Max 20x",
            lines: [
                .progress(label: "Session", used: 38, limit: 100, format: .percent, resetsAt: now.addingTimeInterval(3600), periodDurationMs: 18_000_000),
                .progress(label: "Extra usage", used: 12.50, limit: 50.0, format: .currency(code: "EUR")),
                .values(label: "Extra usage spent", values: [
                    MetricValue(number: 12.50, kind: .dollars, currencyCode: "EUR"),
                ]),
            ],
            lineTitles: ["Extra usage spent": "Spend"],
            refreshedAt: now
        )
        let doc = DeviceSnapshotDocument(
            deviceID: "dev-1",
            deviceName: "MacBook Pro",
            updatedAt: now,
            snapshots: ["claude": claude],
            providerErrors: [:]
        )

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(doc)

        let decoded = try SyncWire.decoder().decode(SnapshotDocument.self, from: data)
        let wireClaude = try XCTUnwrap(decoded.snapshots["claude"])
        XCTAssertEqual(wireClaude.displayTitle(for: "Extra usage spent"), "Spend")
        XCTAssertEqual(wireClaude.displayTitle(for: "Session"), "Session")
        XCTAssertEqual(wireClaude.lines.count, 3)

        guard case .progress(let label, let used, let limit, let format, _, _) = wireClaude.lines[1] else {
            return XCTFail("expected Extra usage progress line")
        }
        XCTAssertEqual(label, "Extra usage")
        XCTAssertEqual(format.kind, .dollars)
        XCTAssertEqual(format.currencyCode, "EUR")
        XCTAssertEqual(
            UsageFormat.remaining(limit - used, limit: limit, format: format),
            "€37.50 of €50.00 left"
        )

        guard case .values(_, let values, _, _) = wireClaude.lines[2] else {
            return XCTFail("expected Extra usage spent values line")
        }
        XCTAssertEqual(values.first?.currencyCode, "EUR")
        XCTAssertEqual(UsageFormat.value(try XCTUnwrap(values.first)), "€12.50")
        XCTAssertEqual(UsageFormat.currency(500, code: "JPY"), "¥500")
    }

    func testUnknownProgressFormatKindDecodesAsUnsupportedInsteadOfDroppingSnapshot() throws {
        let json = """
        {
          "schema": "runway.snapshot.v1",
          "deviceID": "dev-1",
          "deviceName": "Mac",
          "updatedAt": "2026-07-13T01:40:00Z",
          "snapshots": {
            "claude": {
              "providerID": "claude",
              "displayName": "Claude",
              "refreshedAt": "2026-07-13T01:40:00Z",
              "lines": [
                {
                  "type": "progress",
                  "label": "Future Metric",
                  "used": 10,
                  "limit": 100,
                  "format": { "kind": "quantum_credits" }
                },
                {
                  "type": "progress",
                  "label": "Session",
                  "used": 25,
                  "limit": 100,
                  "format": { "kind": "percent" }
                }
              ]
            }
          },
          "providerErrors": {}
        }
        """

        let decoded = try SyncWire.decoder().decode(SnapshotDocument.self, from: Data(json.utf8))
        let wireClaude = try XCTUnwrap(decoded.snapshots["claude"])
        XCTAssertEqual(wireClaude.lines.count, 2)
        if case .unsupported = wireClaude.lines[0] {
            // Expected: unknown progress format degrades to `.unsupported` without failing the Mac.
        } else {
            XCTFail("expected unknown progress format to decode as .unsupported")
        }
        if case .progress(let label, _, _, _, _, _) = wireClaude.lines[1] {
            XCTAssertEqual(label, "Session")
        } else {
            XCTFail("expected sibling Session line to survive")
        }
    }
}
