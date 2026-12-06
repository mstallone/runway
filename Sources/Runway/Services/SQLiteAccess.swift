import Foundation
import SQLite3

protocol SQLiteAccessing: Sendable {
    func queryValue(path: String, sql: String) throws -> String?
    /// Read-only query whose rows come back as a JSON array of objects (sqlite3 `-json` output).
    /// `nil` means the database is absent or the query matched no rows.
    func queryJSONRows(path: String, sql: String) throws -> String?
}

/// Shared path/existence helpers for both SQLite accessors.
private enum SQLitePathHelper {
    static func databaseExists(_ path: String) throws -> Bool {
        do {
            _ = try FileManager.default.attributesOfItem(atPath: expandHome(path))
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return false
        }
    }

    static func immutableURI(forExpandedPath path: String) -> String {
        // Encode `%`, `?`, and `#` in addition to general path characters so filenames containing
        // query/fragment characters stay inside the path portion of the SQLite URI.
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "?#%")
        let encoded = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        // Always use the empty-authority `file://` form for absolute paths so paths starting with
        // `//` are not interpreted as a host authority.
        let prefix = encoded.hasPrefix("/") ? "file://" : "file:"
        return "\(prefix)\(encoded)?immutable=1"
    }
}

/// In-process read-only SQLite accessor backed by macOS's built-in `libsqlite3`. Avoids spawning
/// `/usr/bin/sqlite3` subprocesses on every credential check and history scan while preserving the
/// no-create, 5-second query deadline, and immutable-WAL-fallback guarantees of `SQLiteCLIAccessor`.
struct SQLite3Accessor: SQLiteAccessing {
    private static let busyTimeoutMs: Int32 = 1000
    private static let queryTimeoutSeconds: TimeInterval = 5.0

    func queryValue(path: String, sql: String) throws -> String? {
        guard try SQLitePathHelper.databaseExists(path) else { return nil }
        return try withReadOnlyDatabase(path: path, allowImmutableFallback: false) { db in
            var lines: [String] = []
            try runStatements(db: db, sql: sql) { stmt in
                let colCount = sqlite3_column_count(stmt)
                guard colCount > 0 else { return }
                var fields: [String] = []
                fields.reserveCapacity(Int(colCount))
                for i in 0..<colCount {
                    if let cString = sqlite3_column_text(stmt, i) {
                        fields.append(String(cString: cString))
                    } else {
                        fields.append("")
                    }
                }
                lines.append(fields.joined(separator: "|"))
            }
            let value = lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
    }

    func queryJSONRows(path: String, sql: String) throws -> String? {
        guard try SQLitePathHelper.databaseExists(path) else { return nil }
        return try withReadOnlyDatabase(path: path, allowImmutableFallback: true) { db in
            var rows: [[String: Any]] = []
            try runStatements(db: db, sql: sql) { stmt in
                let colCount = sqlite3_column_count(stmt)
                guard colCount > 0 else { return }
                var row: [String: Any] = Dictionary(minimumCapacity: Int(colCount))
                for i in 0..<colCount {
                    let name = sqlite3_column_name(stmt, i).map(String.init(cString:)) ?? "col\(i)"
                    switch sqlite3_column_type(stmt, i) {
                    case SQLITE_INTEGER:
                        row[name] = sqlite3_column_int64(stmt, i)
                    case SQLITE_FLOAT:
                        let number = sqlite3_column_double(stmt, i)
                        // JSONSerialization raises an uncatchable NSException on Inf/NaN.
                        row[name] = number.isFinite ? number : NSNull()
                    case SQLITE_TEXT:
                        if let cString = sqlite3_column_text(stmt, i) {
                            row[name] = String(cString: cString)
                        } else {
                            row[name] = ""
                        }
                    case SQLITE_BLOB:
                        let length = Int(sqlite3_column_bytes(stmt, i))
                        if length == 0 {
                            row[name] = ""
                        } else if let ptr = sqlite3_column_blob(stmt, i) {
                            let data = Data(bytes: ptr, count: length)
                            row[name] = String(data: data, encoding: .utf8) ?? data.base64EncodedString()
                        } else {
                            row[name] = ""
                        }
                    default:
                        row[name] = NSNull()
                    }
                }
                rows.append(row)
            }
            guard !rows.isEmpty else { return nil }
            let data = try JSONSerialization.data(withJSONObject: rows)
            return String(decoding: data, as: UTF8.self)
        }
    }

    private func withReadOnlyDatabase<T>(
        path: String,
        allowImmutableFallback: Bool,
        body: (OpaquePointer) throws -> T
    ) throws -> T {
        let expanded = expandHome(path)
        do {
            return try openAndRun(filename: expanded, flags: SQLITE_OPEN_READONLY, body: body)
        } catch let error as SQLiteOpenOrStepFailure
            where allowImmutableFallback && error.code == SQLITE_CANTOPEN
        {
            // A WAL-mode database whose -shm/-wal sidecars are missing in a read-only directory
            // cannot be opened plain read-only (SQLite would have to create them). Nothing is
            // writing such a database, so an immutable URI open is safe and side-effect free.
            let uri = SQLitePathHelper.immutableURI(forExpandedPath: expanded)
            do {
                return try openAndRun(filename: uri, flags: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, body: body)
            } catch let retryError as SQLiteOpenOrStepFailure {
                throw SQLiteError.queryFailed(retryError.message)
            }
        } catch let error as SQLiteOpenOrStepFailure {
            throw SQLiteError.queryFailed(error.message)
        }
    }

    private func openAndRun<T>(
        filename: String,
        flags: Int32,
        body: (OpaquePointer) throws -> T
    ) throws -> T {
        var db: OpaquePointer?
        let openStatus = sqlite3_open_v2(filename, &db, flags, nil)
        defer {
            if let db { sqlite3_close_v2(db) }
        }
        guard openStatus == SQLITE_OK, let db else {
            let message = db.flatMap { sqlite3_errmsg($0) }.map(String.init(cString:)) ?? "unable to open database file"
            throw SQLiteOpenOrStepFailure(code: openStatus, message: message)
        }
        sqlite3_busy_timeout(db, Self.busyTimeoutMs)
        var deadline = CFAbsoluteTimeGetCurrent() + Self.queryTimeoutSeconds
        return try withUnsafeMutablePointer(to: &deadline) { deadlinePtr in
            sqlite3_progress_handler(db, 10_000, { ctx -> Int32 in
                guard let ctx else { return 0 }
                let limit = ctx.assumingMemoryBound(to: CFAbsoluteTime.self).pointee
                return CFAbsoluteTimeGetCurrent() >= limit ? 1 : 0
            }, deadlinePtr)
            defer { sqlite3_progress_handler(db, 0, nil, nil) }
            return try body(db)
        }
    }

    private func runStatements(
        db: OpaquePointer,
        sql: String,
        onRow: (OpaquePointer) -> Void
    ) throws {
        try sql.withCString { cSQL in
            var cursor: UnsafePointer<CChar>? = cSQL
            while let current = cursor, current.pointee != 0 {
                var stmt: OpaquePointer?
                var tail: UnsafePointer<CChar>?
                let prepareStatus = sqlite3_prepare_v2(db, current, -1, &stmt, &tail)
                guard prepareStatus == SQLITE_OK else {
                    let message = sqlite3_errmsg(db).map(String.init(cString:)) ?? "prepare failed"
                    throw SQLiteOpenOrStepFailure(code: prepareStatus, message: message)
                }
                cursor = tail
                guard let stmt else { continue }
                defer { sqlite3_finalize(stmt) }
                while true {
                    let stepStatus = sqlite3_step(stmt)
                    if stepStatus == SQLITE_ROW {
                        onRow(stmt)
                    } else if stepStatus == SQLITE_DONE {
                        break
                    } else {
                        let message = sqlite3_errmsg(db).map(String.init(cString:)) ?? "step failed"
                        throw SQLiteOpenOrStepFailure(code: stepStatus, message: message)
                    }
                }
            }
        }
    }

    private struct SQLiteOpenOrStepFailure: Error {
        var code: Int32
        var message: String
    }
}

struct SQLiteCLIAccessor: SQLiteAccessing {
    var processRunner: ProcessRunning

    init(processRunner: ProcessRunning = SystemProcessRunner()) {
        self.processRunner = processRunner
    }

    func queryValue(path: String, sql: String) throws -> String? {
        // A normal sqlite3 open can create a missing database. Credential probes must be read-only and
        // side-effect free, so absence returns nil before a process is launched.
        guard try SQLitePathHelper.databaseExists(path) else { return nil }
        let result = try run(path: path, sql: sql)
        guard result.succeeded else {
            throw SQLiteError.queryFailed(result.stderr)
        }
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    func queryJSONRows(path: String, sql: String) throws -> String? {
        // Same no-create discipline as `queryValue`: absence returns nil before sqlite3 launches.
        guard try SQLitePathHelper.databaseExists(path) else { return nil }
        var result = try run(path: path, sql: sql, json: true)
        if !result.succeeded, result.stderr.contains("unable to open database file") {
            // A WAL-mode database whose -shm/-wal sidecars are missing cannot be opened with
            // -readonly (sqlite3 would have to create them). Nothing is writing such a database,
            // so an immutable open — read-only by definition, no sidecars needed — is safe.
            result = try run(
                path: SQLitePathHelper.immutableURI(forExpandedPath: expandHome(path)),
                sql: sql,
                json: true
            )
        }
        guard result.succeeded else {
            throw SQLiteError.queryFailed(result.stderr)
        }
        let value = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    private func run(
        path: String,
        sql: String,
        json: Bool = false
    ) throws -> ProcessResult {
        var arguments = ["-batch", "-noheader", "-readonly"]
        if json { arguments.append("-json") }
        arguments += [
            "-cmd", ".timeout 1000",
            expandHome(path),
            sql
        ]
        return try processRunner.run(
            executable: "/usr/bin/sqlite3",
            arguments: arguments,
            environment: [:],
            timeout: 5
        )
    }
}

enum SQLiteError: Error, LocalizedError, Equatable {
    case queryFailed(String)

    var errorDescription: String? {
        switch self {
        case .queryFailed(let message):
            return message.isEmpty ? "SQLite query failed." : message
        }
    }
}
