import Foundation
import os

/// Subsystem tags that prefix every log line, keeping lines grep-friendly (`[refresh]`, `[cache]`,
/// `[plugin:claude]`, …). The raw value is the bracketed text and the `os.Logger` category.
enum LogTag: String, Sendable {
    case refresh
    case cache
    case http
    case auth
    case keychain
    case menubar
    case updates
    case config
    case statusItem = "statusitem"
    case localAPI = "localapi"
    case subprocess
    case lifecycle
    case notifications
    case memory

    /// Compound `[plugin:<id>]` / `[auth:<id>]` tags for per-provider lines.
    static func plugin(_ id: String) -> String { "plugin:\(id)" }
    static func auth(_ id: String) -> String { "auth:\(id)" }
}

/// Central logger fanning out to per-category `os.Logger` and `LogFile` under a single cached
/// `LogLevelSetting` floor (refreshed via `reloadLevel()`). Lines below the floor drop before
/// evaluating `@autoclosure` messages; emitted lines pass through `LogRedaction.redactLogMessage`.
///
/// `redactLogMessage` is URL/body-unaware: callers logging URLs or response bodies must pre-redact
/// them via `LogRedaction.redactURL` or `bodyPreview`.
enum AppLog {
    private enum Level: Int {
        case error = 0
        case warn = 1
        case info = 2
        case debug = 3

        var label: String {
            switch self {
            case .error: "ERROR"
            case .warn: "WARN"
            case .info: "INFO"
            case .debug: "DEBUG"
            }
        }

        var osType: OSLogType {
            switch self {
            case .error: .error
            case .warn: .default
            case .info: .info
            case .debug: .debug
            }
        }
    }

    /// Cached level floor (severity ordinal), guarded by a lock so any isolation can read it cheaply.
    private static let levelLock = NSLock()
    private nonisolated(unsafe) static var cachedSeverity = LogLevelSetting.fallback.severity

    /// Per-category `os.Logger` cache, guarded by its own lock.
    private static let loggerLock = NSLock()
    private nonisolated(unsafe) static var loggers: [String: Logger] = [:]

    /// The file sink. Injectable so tests can point it at a temp directory and assert what the level
    /// gate actually writes; production uses the shared `~/Library/Logs/Runway/Runway.log` appender.
    nonisolated(unsafe) static var sink: LogFile = .shared

    /// Serial background queue for file appends so blocking disk I/O stays off caller threads.
    /// `os_log` stays synchronous; call `flushFileSink()` on shutdown to drain pending writes.
    private static let sinkQueue = DispatchQueue(label: "runway.logfile", qos: .utility)

    // MARK: - Lifecycle

    /// Opens the log file, loads the cached level, and emits one startup line. Call first at launch.
    static func bootstrap() {
        sink.open()
        reloadLevel()
        let level = LogLevelSetting.current
        // Abbreviate `$HOME` to `~` so the path survives `redactLogMessage` (which masks `/Users/...`)
        // and the startup line actually self-documents where the log lives.
        let displayPath = (LogFile.url.path as NSString).abbreviatingWithTildeInPath
        info(LogTag.config.rawValue,
             "Runway v\(AppInfo.version) starting (level=\(level.rawValue), log=\(displayPath))")
    }

    /// Re-read the persisted level into the cache. Invoked from the Settings picker `.onChange` so a
    /// level change applies live with no restart.
    static func reloadLevel(from defaults: UserDefaults = .standard) {
        let level = defaults.enumValue(forKey: LogLevelSetting.key, default: LogLevelSetting.fallback)
        apply(level.severity)
    }

    /// Apply a level directly, bypassing `UserDefaults`. The seam tests use to exercise the gate
    /// without racing on global `UserDefaults.standard` state.
    static func reloadLevel(_ level: LogLevelSetting) {
        apply(level.severity)
    }

    private static func apply(_ severity: Int) {
        levelLock.lock()
        cachedSeverity = severity
        levelLock.unlock()
    }

    // MARK: - Public API

    /// `@autoclosure` defers the interpolation: a line below the current level floor is dropped before
    /// its message is built, so a `debug` line genuinely costs nothing when the level is Info.
    static func error(_ tag: String, _ message: @autoclosure () -> String) { emit(.error, tag, message) }
    static func warn(_ tag: String, _ message: @autoclosure () -> String) { emit(.warn, tag, message) }
    static func info(_ tag: String, _ message: @autoclosure () -> String) { emit(.info, tag, message) }
    static func debug(_ tag: String, _ message: @autoclosure () -> String) { emit(.debug, tag, message) }

    // Convenience overloads for the typed tags (the common case).
    static func error(_ tag: LogTag, _ message: @autoclosure () -> String) { emit(.error, tag.rawValue, message) }
    static func warn(_ tag: LogTag, _ message: @autoclosure () -> String) { emit(.warn, tag.rawValue, message) }
    static func info(_ tag: LogTag, _ message: @autoclosure () -> String) { emit(.info, tag.rawValue, message) }
    static func debug(_ tag: LogTag, _ message: @autoclosure () -> String) { emit(.debug, tag.rawValue, message) }

    // MARK: - Emit

    private static func emit(_ level: Level, _ tag: String, _ message: () -> String) {
        // Gate first: a line below the floor builds no message, runs no redaction, hits no sink. The
        // floor governs both os_log and the file, so the level picker is a single honest knob. Errors
        // (severity 0) clear any floor and are never suppressed.
        levelLock.lock()
        let floor = cachedSeverity
        levelLock.unlock()
        guard level.rawValue <= floor else { return }

        let redacted = LogRedaction.redactLogMessage(message())

        logger(for: tag).log(level: level.osType, "[\(tag, privacy: .public)] \(redacted, privacy: .public)")

        let timestamp = RunwayISO8601.string(from: Date())
        // Capture the sink instance now: tests swap `sink`, and their lines must not land in a
        // sink installed later.
        let sink = self.sink
        sinkQueue.async {
            sink.append("\(timestamp) [\(level.label)] [\(tag)] \(redacted)")
        }
    }

    /// Drain pending file appends. App termination calls this so the log's tail survives a quit;
    /// tests call it before asserting on sink contents.
    static func flushFileSink() {
        sinkQueue.sync {}
    }

    private static func logger(for tag: String) -> Logger {
        loggerLock.lock()
        defer { loggerLock.unlock() }
        if let existing = loggers[tag] { return existing }
        let logger = Logger(subsystem: "Runway", category: tag)
        loggers[tag] = logger
        return logger
    }
}

/// The one-shot CLI target's seam to `AppLog` — `AppLog` itself is internal to this module, and
/// the CLI reads the app's persisted log level and drains queued file-log appends before exiting.
public enum RunwayLogging {
    public static func applyLevel(from defaults: UserDefaults) {
        AppLog.reloadLevel(from: defaults)
    }

    public static func warn(_ message: String) {
        AppLog.warn(.refresh, message)
    }

    public static func flushFileSink() {
        AppLog.flushFileSink()
    }
}
