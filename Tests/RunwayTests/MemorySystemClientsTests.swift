import Darwin
import SQLite3
import XCTest
@testable import Runway

final class MemorySystemClientsTests: XCTestCase {
    // MARK: - writeTextPreservingMode

    func testOverwritePreservesExistingFileMode() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("CLAUDE.md").path
        for mode in [0o644, 0o600] {
            try "original".write(toFile: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: path)

            try LocalTextFileAccessor().writeTextPreservingMode(path, "updated")

            XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "updated")
            XCTAssertEqual(try posixMode(of: path), mode)
        }
    }

    func testNewFileDefaultsToSharedMode() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("new-fact.md").path

        let previousUmask = umask(0o022)
        defer { umask(previousUmask) }
        try LocalTextFileAccessor().writeTextPreservingMode(path, "fact body")

        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "fact body")
        XCTAssertEqual(try posixMode(of: path), 0o644)
    }

    func testExclusiveCreateWritesWhenAbsentAndYieldsWhenPresent() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("AGENTS.md").path
        let accessor = LocalTextFileAccessor()

        XCTAssertTrue(try accessor.createTextFileExclusively(path, ""))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "")

        // A second writer's content must stand — the exclusive rename reports EEXIST, no clobber.
        try "the agent's content".write(toFile: path, atomically: true, encoding: .utf8)
        XCTAssertFalse(try accessor.createTextFileExclusively(path, ""))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "the agent's content")
    }

    func testExclusiveCreateFollowsADanglingSymlink() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("real-CLAUDE.md").path
        let link = directory.appendingPathComponent("CLAUDE.md").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        XCTAssertTrue(try LocalTextFileAccessor().createTextFileExclusively(link, "created"),
                      "a dangling link must not read as an existing destination")
        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "created",
                       "creation lands where the link points, like a write-through")
        XCTAssertEqual(try String(contentsOfFile: link, encoding: .utf8), "created",
                       "the link now resolves")
    }

    func testExclusiveCreateThrowsOnASymlinkCycle() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let a = directory.appendingPathComponent("a.md").path
        let b = directory.appendingPathComponent("b.md").path
        try FileManager.default.createSymbolicLink(atPath: a, withDestinationPath: b)
        try FileManager.default.createSymbolicLink(atPath: b, withDestinationPath: a)

        XCTAssertThrowsError(try LocalTextFileAccessor().createTextFileExclusively(a, "x")) { error in
            XCTAssertEqual((error as? POSIXError)?.code, .ELOOP,
                           "a cycle must fail loudly, never read as another writer winning")
        }
    }

    func testModificationDateFollowsSymlinksToTheTarget() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("MEMORY.md").path
        let link = directory.appendingPathComponent("link.md").path
        try "index".write(toFile: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        let past = Date(timeIntervalSinceNow: -3600)
        try FileManager.default.setAttributes([.modificationDate: past], ofItemAtPath: target)

        let viaLink = try XCTUnwrap(MemoryStore.filesystemModificationDate(of: link))

        XCTAssertEqual(viaLink.timeIntervalSince1970, past.timeIntervalSince1970, accuracy: 1,
                       "the contention check must watch the inode reads and writes actually touch")
    }

    func testNewFileHonorsARestrictiveUmask() throws {
        // A 077 umask (a hardened multi-user Mac) must strip group/other bits from brand-new
        // memory files; only *preserving* an existing file's mode may ignore the umask.
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("new-fact.md").path

        let previousUmask = umask(0o077)
        defer { umask(previousUmask) }
        try LocalTextFileAccessor().writeTextPreservingMode(path, "fact body")

        XCTAssertEqual(try posixMode(of: path), 0o600)
    }

    func testPreservingWriteLeavesNoTemporaryFiles() throws {
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("MEMORY.md").path
        try "one".write(toFile: path, atomically: true, encoding: .utf8)

        try LocalTextFileAccessor().writeTextPreservingMode(path, "two")

        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path),
            ["MEMORY.md"]
        )
    }

    func testWritingThroughSymlinkUpdatesTargetAndKeepsTheLink() throws {
        // CLAUDE.md / AGENTS.md are commonly symlinks into a dotfiles repo. The atomic-rename
        // publish must land in the link's target, not replace the link with a regular file.
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let target = directory.appendingPathComponent("dotfiles-CLAUDE.md").path
        let link = directory.appendingPathComponent("CLAUDE.md").path
        try "original".write(toFile: target, atomically: true, encoding: .utf8)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)

        try LocalTextFileAccessor().writeTextPreservingMode(link, "updated")

        XCTAssertEqual(try String(contentsOfFile: target, encoding: .utf8), "updated")
        let linkType = try FileManager.default.attributesOfItem(atPath: link)[.type] as? FileAttributeType
        XCTAssertEqual(linkType, .typeSymbolicLink)
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: link),
            target
        )
    }

    func testWriteTextStillWritesPrivateMode() throws {
        // Regression guard for the shared write path: the credential write must stay 0600.
        let directory = try makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let path = directory.appendingPathComponent("credentials.json").path

        try LocalTextFileAccessor().writeText(path, "secret")

        XCTAssertEqual(try posixMode(of: path), 0o600)
    }

    // MARK: - queryJSONRows

    func testQueryJSONRowsDoesNotCreateMissingDatabase() throws {
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.missing.\(UUID().uuidString).sqlite")

        XCTAssertNil(
            try SQLite3Accessor()
                .queryJSONRows(path: path.path, sql: "SELECT thread_id FROM stage1_outputs")
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }

    func testQueryJSONRowsOpensExistingDatabaseReadOnlyAsJSON() throws {
        let database = try makeSQLiteDatabase(
            setupSQL: "CREATE TABLE stage1_outputs (thread_id TEXT); INSERT INTO stage1_outputs VALUES ('t1');"
        )
        defer { try? FileManager.default.removeItem(at: database) }

        let rows = try SQLite3Accessor()
            .queryJSONRows(path: database.path, sql: "SELECT thread_id FROM stage1_outputs")

        XCTAssertEqual(rows, "[{\"thread_id\":\"t1\"}]")
        XCTAssertThrowsError(
            try SQLite3Accessor()
                .queryJSONRows(path: database.path, sql: "INSERT INTO stage1_outputs VALUES ('t2')")
        )
    }

    func testQueryJSONRowsReturnsNilForEmptyOutput() throws {
        let database = try makeSQLiteDatabase(setupSQL: "CREATE TABLE stage1_outputs (thread_id TEXT);")
        defer { try? FileManager.default.removeItem(at: database) }

        XCTAssertNil(
            try SQLite3Accessor()
                .queryJSONRows(path: database.path, sql: "SELECT thread_id FROM stage1_outputs")
        )
    }

    func testQueryJSONRowsThrowsOnQueryFailure() throws {
        let database = try makeSQLiteDatabase(setupSQL: "CREATE TABLE other (id INT);")
        defer { try? FileManager.default.removeItem(at: database) }

        XCTAssertThrowsError(
            try SQLite3Accessor()
                .queryJSONRows(path: database.path, sql: "SELECT thread_id FROM stage1_outputs")
        ) { error in
            guard case SQLiteError.queryFailed(let message) = error else {
                return XCTFail("Expected SQLiteError.queryFailed, got \(error)")
            }
            XCTAssertTrue(message.contains("no such table"), "Unexpected message: \(message)")
        }
    }

    // MARK: - Helpers

    private func makeTemporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.memory.\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func makeSQLiteDatabase(setupSQL: String) throws -> URL {
        let database = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.existing.\(UUID().uuidString).sqlite")
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(database.path, &db), SQLITE_OK)
        defer { sqlite3_close(db) }
        XCTAssertEqual(sqlite3_exec(db, setupSQL, nil, nil, nil), SQLITE_OK)
        return database
    }

    private func posixMode(of path: String) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: path)
        let permissions = try XCTUnwrap(attributes[.posixPermissions] as? NSNumber)
        return permissions.intValue & 0o777
    }
}
