import Foundation

/// Persisted minimum log level written to the file log.
/// Defaults to `.info`; `.debug` is opt-in.
enum LogLevelSetting: String, Hashable, Sendable, CaseIterable, UserDefaultsBacked {
    case error
    case warn
    case info
    case debug

    static let key = "logLevel"

    static var fallback: LogLevelSetting { .info }

    /// Title-case label for the Settings picker.
    var label: String {
        switch self {
        case .error: "Error"
        case .warn: "Warning"
        case .info: "Info"
        case .debug: "Debug"
        }
    }

    /// Higher values are more verbose; a line is written when `lineLevel.severity <= self.severity`.
    var severity: Int {
        switch self {
        case .error: 0
        case .warn: 1
        case .info: 2
        case .debug: 3
        }
    }
}
