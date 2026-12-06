import SQLite3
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

    func testSQLiteQueryDoesNotCreateMissingDatabase() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.missing.\(UUID().uuidString).sqlite")

        XCTAssertNil(
            try SQLite3Accessor()
                .queryValue(path: path.path, sql: "SELECT value FROM ItemTable LIMIT 1")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    func testSQLiteQueryOpensExistingDatabaseReadOnly() throws {
        let database = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.existing.\(UUID().uuidString).sqlite")
        defer { try? FileManager.default.removeItem(at: database) }

        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, "CREATE TABLE ItemTable (value TEXT); INSERT INTO ItemTable VALUES ('ok');", nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)

        XCTAssertEqual(
            try SQLite3Accessor().queryValue(path: database.path, sql: "SELECT value FROM ItemTable LIMIT 1"),
            "ok"
        )
        XCTAssertThrowsError(
            try SQLite3Accessor().queryValue(path: database.path, sql: "INSERT INTO ItemTable VALUES ('nope')")
        )
    }
}
