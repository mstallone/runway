import Foundation

/// Shared ISO-8601 date parsing/formatting used by multiple providers and the local API. Normalizes
/// the various timestamp shapes providers return (space-separated, " UTC" suffix, variable fractional
/// digits) before parsing.
enum RunwayISO8601 {
    static func string(from date: Date) -> String {
        formatter(fractionalSeconds: true).string(from: date)
    }

    static func date(from value: String) -> Date? {
        if let fast = fastParseUTF8(value) {
            return fast
        }
        let normalized = normalizeTimestamp(value)
        return formatter(fractionalSeconds: true).date(from: normalized) ??
        formatter(fractionalSeconds: false).date(from: normalized)
    }

    /// Zero-allocation UTF-8 parser for `YYYY-MM-DD[T ]HH:MM:SS(.frac)?(Z| UTC|[+-]HH:MM)?`.
    /// Truncates fractional seconds to milliseconds to match the Foundation fallback exactly.
    private static func fastParseUTF8(_ raw: String) -> Date? {
        var mutable = raw
        return mutable.withUTF8 { bytes -> Date? in
            var start = 0
            var end = bytes.count
            while start < end, isASCIIWhitespace(bytes[start]) { start += 1 }
            while end > start, isASCIIWhitespace(bytes[end - 1]) { end -= 1 }
            let count = end - start
            guard count >= 19 else { return nil }

            // Strip optional " UTC" suffix (treated as Z).
            var hasUTCSuffix = false
            if count >= 23,
               bytes[end - 4] == 0x20,
               bytes[end - 3] == 0x55, // U
               bytes[end - 2] == 0x54, // T
               bytes[end - 1] == 0x43  // C
            {
                end -= 4
                hasUTCSuffix = true
            }

            let sep = bytes[start + 10]
            guard bytes[start + 4] == 0x2D, // -
                  bytes[start + 7] == 0x2D, // -
                  sep == 0x54 || sep == 0x20, // T or space
                  bytes[start + 13] == 0x3A, // :
                  bytes[start + 16] == 0x3A  // :
            else { return nil }

            guard let year = parse4Digits(bytes, at: start),
                  let month = parse2Digits(bytes, at: start + 5),
                  let day = parse2Digits(bytes, at: start + 8),
                  let hour = parse2Digits(bytes, at: start + 11),
                  let minute = parse2Digits(bytes, at: start + 14),
                  let second = parse2Digits(bytes, at: start + 17)
            else { return nil }

            guard month >= 1, month <= 12,
                  day >= 1, day <= daysInMonth(year: year, month: month),
                  hour <= 23, minute <= 59, second <= 59
            else { return nil }

            var idx = start + 19
            var millis = 0
            if idx < end, bytes[idx] == 0x2E { // .
                idx += 1
                var fracDigits = 0
                var scale = 100
                while idx < end, bytes[idx] >= 0x30, bytes[idx] <= 0x39 {
                    if scale > 0 {
                        millis += Int(bytes[idx] - 0x30) * scale
                        scale /= 10
                    }
                    fracDigits += 1
                    idx += 1
                }
                guard fracDigits > 0 else { return nil }
            }

            var tzOffsetSeconds = 0
            if hasUTCSuffix {
                guard idx == end else { return nil }
            } else if idx == end {
                tzOffsetSeconds = 0
            } else if idx + 1 == end, bytes[idx] == 0x5A { // Z
                tzOffsetSeconds = 0
            } else if idx + 6 == end,
                      (bytes[idx] == 0x2B || bytes[idx] == 0x2D), // + or -
                      bytes[idx + 3] == 0x3A, // :
                      let tzHour = parse2Digits(bytes, at: idx + 1),
                      let tzMinute = parse2Digits(bytes, at: idx + 4),
                      tzHour <= 23, tzMinute <= 59
            {
                let sign = bytes[idx] == 0x2D ? -1 : 1
                tzOffsetSeconds = sign * (tzHour * 3_600 + tzMinute * 60)
            } else {
                return nil
            }

            let days = daysFromCivil(year: year, month: month, day: day)
            let wholeSeconds = days * 86_400 + hour * 3_600 + minute * 60 + second - tzOffsetSeconds
            return Date(timeIntervalSince1970: Double(wholeSeconds) + Double(millis) / 1000.0)
        }
    }

    @inline(__always)
    private static func isASCIIWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    @inline(__always)
    private static func parse2Digits(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> Int? {
        let d0 = bytes[offset] &- 0x30
        let d1 = bytes[offset + 1] &- 0x30
        guard d0 <= 9, d1 <= 9 else { return nil }
        return Int(d0) * 10 + Int(d1)
    }

    @inline(__always)
    private static func parse4Digits(_ bytes: UnsafeBufferPointer<UInt8>, at offset: Int) -> Int? {
        guard let hi = parse2Digits(bytes, at: offset),
              let lo = parse2Digits(bytes, at: offset + 2)
        else { return nil }
        return hi * 100 + lo
    }

    @inline(__always)
    private static func daysInMonth(year: Int, month: Int) -> Int {
        switch month {
        case 1, 3, 5, 7, 8, 10, 12: return 31
        case 4, 6, 9, 11: return 30
        case 2:
            let isLeap = (year % 4 == 0) && (year % 100 != 0 || year % 400 == 0)
            return isLeap ? 29 : 28
        default: return 0
        }
    }

    /// Howard Hinnant's civil-from-days inverse: days relative to 1970-01-01.
    @inline(__always)
    private static func daysFromCivil(year: Int, month: Int, day: Int) -> Int {
        let y = month <= 2 ? year - 1 : year
        let era = (y >= 0 ? y : y - 399) / 400
        let yoe = y - era * 400
        let doy = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
        let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy
        return era * 146_097 + doe - 719_468
    }

    private static func normalizeTimestamp(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return s }

        if s.hasSuffix(" UTC") {
            s = String(s.dropLast(4)) + "Z"
        }

        guard let match = timestampPattern.firstMatch(
            in: s,
            range: NSRange(s.startIndex..., in: s)
        ),
              let dateRange = Range(match.range(at: 1), in: s),
              let timeRange = Range(match.range(at: 2), in: s)
        else {
            return s
        }

        let head = "\(s[dateRange])T\(s[timeRange])"
        var frac = ""
        if match.range(at: 3).location != NSNotFound,
           let fracRange = Range(match.range(at: 3), in: s) {
            var digits = String(s[fracRange]).dropFirst()
            if digits.count > 3 {
                digits = digits.prefix(3)
            }
            while digits.count < 3 {
                digits.append("0")
            }
            frac = ".\(digits)"
        }

        var tz = "Z"
        if match.range(at: 4).location != NSNotFound,
           let tzRange = Range(match.range(at: 4), in: s) {
            tz = String(s[tzRange])
        }

        return head + frac + tz
    }

    private static let timestampPattern = try! NSRegularExpression(
        pattern: #"^(\d{4}-\d{2}-\d{2})[T ](\d{2}:\d{2}:\d{2})(\.\d+)?(Z|[+-]\d{2}:\d{2})?$"#
    )

    private nonisolated(unsafe) static let fractionalFormatter = makeFormatter(fractionalSeconds: true)
    private nonisolated(unsafe) static let plainFormatter = makeFormatter(fractionalSeconds: false)

    private static func formatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        fractionalSeconds ? fractionalFormatter : plainFormatter
    }

    private static func makeFormatter(fractionalSeconds: Bool) -> ISO8601DateFormatter {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = fractionalSeconds
            ? [.withInternetDateTime, .withFractionalSeconds]
            : [.withInternetDateTime]
        return formatter
    }
}
