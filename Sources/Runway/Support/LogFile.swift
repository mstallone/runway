import Foundation
import os

/// Thread-safe, lock-guarded file appender with single-archive rotation (`Runway.1.log`) at
/// `maxBytes` (~20 MB total disk cap). Rotates oversize files on open; on I/O failure, logs to
/// `os.Logger` and disables itself for the session.
final class LogFile: @unchecked Sendable {
    /// Shared log sink (`~/Library/Logs/Runway/Runway.log`), redirected to a per-process temp
    /// directory during XCTest runs so tests never pollute the user's log file.
    static let shared: LogFile = {
        let environment = ProcessInfo.processInfo.environment
        if environment["XCTestConfigurationFilePath"] != nil
            || environment["XCTestBundlePath"] != nil
            || NSClassFromString("XCTestCase") != nil
        {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
                "RunwayTests-logs-\(ProcessInfo.processInfo.processIdentifier)", isDirectory: true
            )
            return LogFile(directory: directory, fileName: "Runway.log")
        }
        return LogFile(directory: defaultDirectory(), fileName: "Runway.log")
    }()

    /// The advertised log path (logged at startup, copied/revealed from Settings). Derived from the
    /// shared sink so the path shown to the user always equals where logs are actually written.
    static let url: URL = shared.fileURL

    static let defaultMaxBytes = 10_000_000

    /// Where this sink actually writes. Exposed (read-only) so `url` can derive the advertised path
    /// from the single source of truth rather than recomputing it.
    let fileURL: URL
    private let archiveURL: URL
    private let directory: URL
    private let maxBytes: Int
    private let fallbackLogger = Logger(subsystem: "Runway", category: "logfile")

    private let lock = NSLock()
    private var handle: FileHandle?
    private var size = 0
    private var disabled = false
    private var opened = false

    /// - Parameters:
    ///   - directory: folder containing the log file (created on open if missing).
    ///   - fileName: log file name (archive inserts `.1` before the extension).
    ///   - maxBytes: rotation size cap in bytes (default 10 MB).
    init(directory: URL, fileName: String, maxBytes: Int = defaultMaxBytes) {
        self.directory = directory
        self.fileURL = directory.appendingPathComponent(fileName)
        self.maxBytes = maxBytes
        let base = (fileName as NSString).deletingPathExtension
        let ext = (fileName as NSString).pathExtension
        let archiveName = ext.isEmpty ? "\(base).1" : "\(base).1.\(ext)"
        self.archiveURL = directory.appendingPathComponent(archiveName)
    }

    static func defaultDirectory() -> URL {
        // `.first` with a fallback rather than `[0]`: the lookup effectively always resolves on stock
        // macOS, but a force-index would crash the app at launch (this runs during `bootstrap()`) if it
        // ever returned empty in an unusual container. A non-ideal-but-valid directory keeps the app alive.
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return library.appendingPathComponent("Logs/Runway", isDirectory: true)
    }

    /// Create the directory and file, seed the in-memory size from disk, and perform the launch-time
    /// trim (rotate once if an already-oversize file is left over from a long-dead session). Idempotent.
    func open() {
        lock.lock()
        defer { lock.unlock() }
        guard !opened else { return }
        opened = true
        do {
            try openLocked()
        } catch {
            failLocked("open failed: \(error.localizedDescription)")
        }
    }

    /// Append one already-formatted line (a newline is added). Rotates first if the line would push the
    /// file past the cap. No-op once the sink is disabled.
    func append(_ line: String) {
        lock.lock()
        defer { lock.unlock() }
        guard !disabled else { return }
        if !opened {
            opened = true
            do {
                try openLocked()
            } catch {
                failLocked("open failed: \(error.localizedDescription)")
                return
            }
        }
        guard handle != nil else { return }

        let data = Data("\(line)\n".utf8)
        if size + data.count > maxBytes {
            do {
                try rotateLocked()
            } catch {
                failLocked("rotate failed: \(error.localizedDescription)")
                return
            }
        }
        // Re-fetch after a possible rotation, which swaps the handle out.
        guard let liveHandle = handle else { return }
        do {
            try liveHandle.write(contentsOf: data)
            size += data.count
        } catch {
            failLocked("write failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Locked internals (caller holds `lock`)

    private func openLocked() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: fileURL.path) {
            FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        }
        let handle = try FileHandle(forWritingTo: fileURL)
        let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path)
        self.handle = handle
        self.size = (attributes?[.size] as? Int) ?? 0
        // Launch-time trim: a leftover oversize file is rotated once before the first write.
        if self.size > maxBytes {
            try rotateLocked()
        } else {
            try handle.seekToEnd()
        }
    }

    private func rotateLocked() throws {
        try handle?.close()
        handle = nil
        if FileManager.default.fileExists(atPath: archiveURL.path) {
            try FileManager.default.removeItem(at: archiveURL)
        }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            try FileManager.default.moveItem(at: fileURL, to: archiveURL)
        }
        FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        handle = try FileHandle(forWritingTo: fileURL)
        size = 0
    }

    private func failLocked(_ message: String) {
        fallbackLogger.error("File log sink disabled: \(message, privacy: .public)")
        try? handle?.close()
        handle = nil
        disabled = true
    }
}
