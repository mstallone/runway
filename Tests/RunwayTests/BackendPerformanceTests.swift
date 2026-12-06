import Foundation
import SQLite3
import XCTest
@testable import Runway

final class BackendPerformanceTests: XCTestCase {
    private var tempDir: URL!

    override func setUpWithError() throws {
        tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("runway-perf-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tempDir.path)
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - SQLite3Accessor

    func testSQLite3AccessorMissingDatabaseReturnsNilWithoutCreatingFile() throws {
        let missing = tempDir.appendingPathComponent("does-not-exist.sqlite").path
        let sqlite = SQLite3Accessor()

        XCTAssertNil(try sqlite.queryValue(path: missing, sql: "SELECT 1;"))
        XCTAssertNil(try sqlite.queryJSONRows(path: missing, sql: "SELECT 1 AS a;"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing))
    }

    func testSQLite3AccessorQueryValueAndJSONRowsHandleTypesNonFiniteFloatsAndSpecialPaths() throws {
        let specialDir = tempDir.appendingPathComponent("dir with #?% spaces", isDirectory: true)
        try FileManager.default.createDirectory(at: specialDir, withIntermediateDirectories: true)
        let dbPath = specialDir.appendingPathComponent("sample #1?x=2%20.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        let setupSQL = """
            CREATE TABLE items (id INTEGER, score REAL, name TEXT, note TEXT, raw BLOB);
            INSERT INTO items VALUES (1, 2.5, 'alpha', NULL, X'6869');
            INSERT INTO items VALUES (2, 1e999, 'beta', 'ok', X'');
            """
        XCTAssertEqual(sqlite3_exec(db, setupSQL, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)

        let sqlite = SQLite3Accessor()
        let single = try sqlite.queryValue(path: dbPath, sql: "SELECT id, name, note FROM items ORDER BY id;")
        XCTAssertEqual(single, "1|alpha|\n2|beta|ok")
        XCTAssertNil(try sqlite.queryValue(path: dbPath, sql: "SELECT note FROM items WHERE id = 1;"))

        let json = try XCTUnwrap(
            try sqlite.queryJSONRows(path: dbPath, sql: "SELECT id, score, name, note, raw FROM items ORDER BY id;")
        )
        let parsed = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        )
        XCTAssertEqual(parsed.count, 2)
        XCTAssertEqual(parsed[0]["id"] as? Int, 1)
        XCTAssertEqual(parsed[0]["score"] as? Double, 2.5)
        XCTAssertEqual(parsed[0]["name"] as? String, "alpha")
        XCTAssertTrue(parsed[0]["note"] is NSNull)
        XCTAssertEqual(parsed[0]["raw"] as? String, "hi")
        XCTAssertTrue(parsed[1]["score"] is NSNull, "non-finite REAL (Inf) must map to NSNull instead of crashing JSONSerialization")
        XCTAssertEqual(parsed[1]["name"] as? String, "beta")
        XCTAssertEqual(parsed[1]["note"] as? String, "ok")

        XCTAssertNil(try sqlite.queryJSONRows(path: dbPath, sql: "SELECT * FROM items WHERE id = 999;"))
    }

    func testSQLite3AccessorQueryJSONRowsFallsBackToImmutableInReadOnlyWALDirectory() throws {
        let roDir = tempDir.appendingPathComponent("wal-ro", isDirectory: true)
        try FileManager.default.createDirectory(at: roDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path)
        }
        let dbPath = roDir.appendingPathComponent("wal #test?.sqlite").path
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(dbPath, &db), SQLITE_OK)
        let setupSQL = """
            PRAGMA journal_mode=WAL;
            CREATE TABLE rows (id INTEGER, label TEXT);
            INSERT INTO rows VALUES (7, 'kept');
            """
        XCTAssertEqual(sqlite3_exec(db, setupSQL, nil, nil, nil), SQLITE_OK)
        XCTAssertEqual(sqlite3_close(db), SQLITE_OK)

        // Remove WAL sidecars and lock the directory read-only (0500) so plain read-only open
        // hits SQLITE_CANTOPEN and must fall back to `?immutable=1` without creating sidecars.
        try? FileManager.default.removeItem(atPath: dbPath + "-wal")
        try? FileManager.default.removeItem(atPath: dbPath + "-shm")
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)

        let sqlite = SQLite3Accessor()
        let json = try XCTUnwrap(
            try sqlite.queryJSONRows(path: dbPath, sql: "SELECT id, label FROM rows;")
        )
        let parsed = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [[String: Any]]
        )
        XCTAssertEqual(parsed.count, 1)
        XCTAssertEqual(parsed[0]["id"] as? Int, 7)
        XCTAssertEqual(parsed[0]["label"] as? String, "kept")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbPath + "-wal"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: dbPath + "-shm"))
    }

    // MARK: - RunwayISO8601 UTF-8 fast path

    func testRunwayISO8601FastPathMatchesExpectedTimestampsAndRejectsGarbage() throws {
        XCTAssertNotNil(RunwayISO8601.date(from: "2024-02-29T12:00:00Z"))
        XCTAssertNil(RunwayISO8601.date(from: "not-a-timestamp"))
        XCTAssertNil(RunwayISO8601.date(from: "   "))

        // Fractional truncation to ms and padding.
        let micro = try XCTUnwrap(RunwayISO8601.date(from: "  2026-07-03T04:01:09.238999+00:00  "))
        let milli = try XCTUnwrap(RunwayISO8601.date(from: "2026-07-03T04:01:09.238Z"))
        XCTAssertEqual(micro.timeIntervalSince1970, milli.timeIntervalSince1970, accuracy: 0.0001)

        let oneDigit = try XCTUnwrap(RunwayISO8601.date(from: "2026-07-03 04:01:09.5 UTC"))
        let threeDigit = try XCTUnwrap(RunwayISO8601.date(from: "2026-07-03T04:01:09.500Z"))
        XCTAssertEqual(oneDigit.timeIntervalSince1970, threeDigit.timeIntervalSince1970, accuracy: 0.0001)

        // Non-zero positive and negative offsets.
        let plus = try XCTUnwrap(RunwayISO8601.date(from: "2026-07-03T09:31:09+05:30"))
        let minus = try XCTUnwrap(RunwayISO8601.date(from: "2026-07-02T20:01:09-08:00"))
        let utc = try XCTUnwrap(RunwayISO8601.date(from: "2026-07-03T04:01:09Z"))
        XCTAssertEqual(plus.timeIntervalSince1970, utc.timeIntervalSince1970, accuracy: 0.0001)
        XCTAssertEqual(minus.timeIntervalSince1970, utc.timeIntervalSince1970, accuracy: 0.0001)
    }

    // MARK: - IncrementalJSONLScanner.outputIfChanged

    func testOutputIfChangedReturnsUnchangedWhenInputsMatchAndUpdatedOnGrowth() async throws {
        struct Row: Codable, Sendable, Equatable { var value: String }
        let fileURL = tempDir.appendingPathComponent("log.jsonl")
        try Data("one\n".utf8).write(to: fileURL)

        let scanner = IncrementalJSONLScanner<Row>()
        let parser = JSONLTailParser<Row>(parseChunk: { chunk, _ in
            let rows = chunk.split(separator: UInt8(ascii: "\n"))
                .map { Row(value: String(decoding: $0, as: UTF8.self)) }
            return (items: rows, state: nil)
        })
        let since = Date(timeIntervalSince1970: 0)
        let files1 = JSONLScanning.jsonlFiles(under: tempDir)
        let digest1 = JSONLScanning.digest(of: files1)

        let first = await scanner.outputIfChanged(
            from: files1,
            since: since,
            cacheIdentity: "test",
            filesDigest: digest1,
            matchingRevision: nil,
            matchingDigest: nil,
            tailParser: parser
        )
        guard case .updated(let out1) = first else {
            return XCTFail("initial scan must return .updated")
        }
        XCTAssertEqual(out1.items, [Row(value: "one")])

        // Same files + matching revision/digest -> .unchanged without copying items.
        let second = await scanner.outputIfChanged(
            from: files1,
            since: since,
            cacheIdentity: "test",
            filesDigest: digest1,
            matchingRevision: out1.revision,
            matchingDigest: digest1,
            tailParser: parser
        )
        guard case .unchanged(let rev2) = second else {
            return XCTFail("unchanged inputs must return .unchanged")
        }
        XCTAssertEqual(rev2, out1.revision)

        // Append a new line -> .updated with both rows and bumped revision.
        try Data("one\ntwo\n".utf8).write(to: fileURL)
        let files2 = JSONLScanning.jsonlFiles(under: tempDir)
        let digest2 = JSONLScanning.digest(of: files2)
        let third = await scanner.outputIfChanged(
            from: files2,
            since: since,
            cacheIdentity: "test",
            filesDigest: digest2,
            matchingRevision: out1.revision,
            matchingDigest: digest1,
            tailParser: parser
        )
        guard case .updated(let out3) = third else {
            return XCTFail("appended file must return .updated")
        }
        XCTAssertEqual(out3.items, [Row(value: "one"), Row(value: "two")])
        XCTAssertGreaterThan(out3.revision, out1.revision)
    }

    // MARK: - ProviderSnapshotCache.persistPendingOffMain

    @MainActor
    func testPersistPendingOffMainWritesDeferredSnapshots() async {
        let suite = "runway.tests.perf.snapshotcache.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)

        let cache = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        let snapshot = ProviderSnapshot(
            providerID: "claude",
            displayName: "Claude",
            lines: [.progress(label: "Session", used: 42, limit: 100, format: .percent)]
        )
        cache.store(snapshot, persist: false)
        await cache.persistPendingOffMain()

        let reloaded = ProviderSnapshotCache(userDefaults: defaults, storageKey: "snapshots")
        let loaded = reloaded.loadSnapshots(providerIDs: ["claude"])
        XCTAssertEqual(loaded["claude"]?.providerID, "claude")
    }
}
