import Foundation

/// Shared background refresh cadence and snapshot-cache TTL.
enum RefreshSetting {
    static let defaultMinutes = 5
    static let interval = TimeInterval(defaultMinutes * 60)
    /// Reduced polling cadence while an account's blocking quota is exhausted and has not reset yet.
    static let exhaustedMinutes = 30
    static let exhaustedInterval = TimeInterval(exhaustedMinutes * 60)
}
