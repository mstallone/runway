import Foundation

/// Shared background refresh cadence and snapshot-cache TTL.
enum RefreshSetting {
    static let defaultMinutes = 5
    static let interval = TimeInterval(defaultMinutes * 60)
}
