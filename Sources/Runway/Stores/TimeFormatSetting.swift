import Foundation
import os

/// Wall-clock format for absolute reset times: system locale default or explicit 12h/24h override.
enum TimeFormatSetting: String, Hashable, Sendable, CaseIterable, UserDefaultsBacked {
    case auto
    case twelveHour = "12h"
    case twentyFourHour = "24h"

    static let key = "timeFormat"
    static var fallback: TimeFormatSetting { .auto }

    private struct StyleKey: Hashable, Sendable {
        let setting: TimeFormatSetting
        let locale: Locale
    }

    private static let maxCachedStyles = 32
    private static let styleCache = OSAllocatedUnfairLock<[StyleKey: Date.FormatStyle]>(initialState: [:])

    // `current` (the user's current choice, read live) comes from `UserDefaultsBacked`.

    var label: String {
        switch self {
        case .auto: return "Auto"
        case .twelveHour: return "12-hour"
        case .twentyFourHour: return "24-hour"
        }
    }

    /// Short time string ("5:30 PM" / "17:30") honoring the override, via a cached `Date.FormatStyle`.
    func shortTime(_ date: Date, base: Locale = .current) -> String {
        let style = Self.formatStyle(for: self, base: base)
        return date.formatted(style)
    }

    func dateAndTime(_ date: Date, base: Locale = .current) -> String {
        let locale = self == .auto ? base : Self.formatStyle(for: self, base: base).locale
        return date.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened, locale: locale))
    }

    private static func formatStyle(for setting: TimeFormatSetting, base: Locale) -> Date.FormatStyle {
        let key = StyleKey(setting: setting, locale: base)
        return styleCache.withLock { cache in
            if let existing = cache[key] {
                return existing
            }
            var components = Locale.Components(locale: base)
            switch setting {
            case .auto:
                break
            case .twelveHour:
                components.hourCycle = .oneToTwelve
            case .twentyFourHour:
                components.hourCycle = .zeroToTwentyThree
            }
            let style = Date.FormatStyle(date: .omitted, time: .shortened, locale: Locale(components: components))
            if cache.count >= maxCachedStyles {
                cache.removeAll(keepingCapacity: true)
            }
            cache[key] = style
            return style
        }
    }
}
