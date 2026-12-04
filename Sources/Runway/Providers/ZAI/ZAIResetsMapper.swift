import Foundation

/// Maps Z.ai's read-only `GET /api/biz/customer-package-reset/list?targetType=PERSONAL` payload
/// into the `Rate Limit Resets` metric line. Collects available, unexpired Session (`fiveHourResets`)
/// and Weekly (`weekResets`) reset records, earliest expiry first.
enum ZAIResetsMapper {
    static let lineLabel = "Rate Limit Resets"

    /// Z.ai writes reset expiry timestamps as `yyyy-MM-dd HH:mm:ss` in UTC+8.
    static func expiry(from text: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 8 * 60 * 60)
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        guard let date = formatter.date(from: text), formatter.string(from: date) == text else {
            return nil
        }
        return date
    }

    /// Returns the sorted expiry instants of all available, unexpired resets across both windows.
    /// Throws `ZAIUsageError.invalidResponse` on malformed payloads or `success: false`.
    static func expiries(from body: Data, now: Date) throws -> [Date] {
        guard let root = ProviderParse.jsonObject(body),
              (root["success"] as? Bool) != false,
              let data = root["data"] as? [String: Any]
        else {
            throw ZAIUsageError.invalidResponse
        }

        let listKeys = ["fiveHourResets", "weekResets"]
        guard listKeys.contains(where: { data.keys.contains($0) }) else {
            throw ZAIUsageError.invalidResponse
        }

        var result: [Date] = []
        for listKey in listKeys {
            guard let rawList = data[listKey], !(rawList is NSNull) else { continue }
            guard let records = rawList as? [[String: Any]] else {
                throw ZAIUsageError.invalidResponse
            }
            for record in records {
                guard let available = record["available"] as? Bool else {
                    throw ZAIUsageError.invalidResponse
                }
                guard available else { continue }
                guard let text = record["expireTime"] as? String,
                      let expiresAt = expiry(from: text)
                else {
                    throw ZAIUsageError.invalidResponse
                }
                if expiresAt > now {
                    result.append(expiresAt)
                }
            }
        }
        return result.sorted()
    }

    static func line(from body: Data, now: Date) throws -> MetricLine {
        let sorted = try expiries(from: body, now: now)
        return .values(
            label: lineLabel,
            values: [MetricValue(number: Double(sorted.count), kind: .count, label: "available")],
            expiriesAt: sorted
        )
    }
}
