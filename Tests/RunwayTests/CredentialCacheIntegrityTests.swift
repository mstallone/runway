import XCTest
@testable import Runway

final class CredentialSystemClientIntegrityTests: XCTestCase {
    func testReadTextIfPresentReturnsNilOnlyForMissingFile() throws {
        let missing = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.missing.\(UUID().uuidString)")
        XCTAssertNil(try LocalTextFileAccessor().readTextIfPresent(missing.path))

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.directory.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertThrowsError(try LocalTextFileAccessor().readTextIfPresent(directory.path))
    }

    func testSQLiteQueryDoesNotLaunchForMissingDatabase() throws {
        let runner = CredentialCountingProcessRunner()
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.missing.\(UUID().uuidString).sqlite")

        XCTAssertNil(
            try SQLiteCLIAccessor(processRunner: runner)
                .queryValue(path: path.path, sql: "SELECT value FROM ItemTable LIMIT 1")
        )
        XCTAssertEqual(runner.callCount, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    func testSQLiteQueryOpensExistingDatabaseReadOnly() throws {
        let database = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.existing.\(UUID().uuidString).sqlite")
        try Data().write(to: database)
        defer { try? FileManager.default.removeItem(at: database) }
        let runner = CredentialCountingProcessRunner()

        XCTAssertNil(
            try SQLiteCLIAccessor(processRunner: runner)
                .queryValue(path: database.path, sql: "SELECT value FROM ItemTable LIMIT 1")
        )
        XCTAssertEqual(runner.callCount, 1)
        XCTAssertTrue(runner.lastArguments.contains("-readonly"))
    }
}

private final class CredentialCountingProcessRunner: ProcessRunning, @unchecked Sendable {
    private(set) var callCount = 0
    private(set) var lastArguments: [String] = []

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult {
        callCount += 1
        lastArguments = arguments
        return ProcessResult(exitCode: 0, stdout: "", stderr: "")
    }
}
