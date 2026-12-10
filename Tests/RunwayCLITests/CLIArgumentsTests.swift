import XCTest
@testable import RunwayCLI

final class CLIArgumentsTests: XCTestCase {
    func testParsesProviderAndForce() throws {
        let parsed = try CLIArguments.parse(["Codex", "--force"])
        XCTAssertEqual(parsed.providerID, "codex")
        XCTAssertTrue(parsed.force)
        XCTAssertFalse(parsed.json)
        XCTAssertFalse(parsed.watch)
    }

    func testParsesGraphicalAndJSONFlags() throws {
        let jsonArgs = try CLIArguments.parse(["claude", "--json"])
        XCTAssertEqual(jsonArgs.providerID, "claude")
        XCTAssertTrue(jsonArgs.json)
        XCTAssertTrue(jsonArgs.outputsJSON(isStdoutTTY: true))
        XCTAssertTrue(jsonArgs.outputsJSON(isStdoutTTY: false))

        let watchArgs = try CLIArguments.parse(["-w", "-a", "--no-color"])
        XCTAssertTrue(watchArgs.watch)
        XCTAssertTrue(watchArgs.showAll)
        XCTAssertTrue(watchArgs.noColor)
        XCTAssertFalse(watchArgs.outputsJSON(isStdoutTTY: true))

        let defaultArgs = try CLIArguments.parse([])
        XCTAssertFalse(defaultArgs.outputsJSON(isStdoutTTY: true))
        XCTAssertTrue(defaultArgs.outputsJSON(isStdoutTTY: false))
    }

    func testRejectsConflictingOrUnknownOptionsAndMultipleProviders() {
        XCTAssertThrowsError(try CLIArguments.parse(["--watch", "--json"]))
        XCTAssertThrowsError(try CLIArguments.parse(["--unknown"]))
        XCTAssertThrowsError(try CLIArguments.parse(["claude", "codex"]))
    }
}
