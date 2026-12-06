import Foundation

/// Turns `GET /zen/go/v1/usage` into the three Go plan meters. The endpoint reports percent used
/// (same numbers as the OpenCode dashboard) plus an ISO reset time — not dollar spend — so each row
/// is a `.percent` progress meter.
enum OpenCodeUsageMapper {
    /// Tolerance for matching an untouched rolling session's `now + period` placeholder reset;
    /// two seconds covers whole-second rounding on both the reset timestamp and HTTP `Date` header.
    static let placeholderResetTolerance: TimeInterval = 2

    /// `requestedAt` and `receivedAt` are the local times just before the request was sent and just
    /// after its response arrived.
    static func meterLines(_ response: HTTPResponse, requestedAt: Date, receivedAt: Date) throws -> [MetricLine] {
        guard let body = ProviderParse.jsonObject(response.body) else {
            throw OpenCodeUsageError.invalidResponse
        }
        // Prefer the server's `Date` header to avoid Mac clock skew; fall back to the request
        // flight interval when `Date` is absent or unparseable.
        let serverDate = response.header("date")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap(HTTPDateFormatter.date(from:))
        let serverTime = serverDate.map { $0...$0 } ?? min(requestedAt, receivedAt)...max(requestedAt, receivedAt)
        return try meterLines(body: body, serverTime: serverTime)
    }

    /// `serverTime` bounds the instant the server answered: a single instant when it is known.
    static func meterLines(body: [String: Any], serverTime: ClosedRange<Date>) throws -> [MetricLine] {
        guard let usage = body["usage"] as? [String: Any] else {
            throw OpenCodeUsageError.invalidResponse
        }
        return [
            try window(usage["rolling"], label: "Session", periodMs: MetricPeriod.sessionMs,
                       serverTime: serverTime, isRollingSession: true),
            try window(usage["weekly"], label: "Weekly", periodMs: MetricPeriod.weekMs, serverTime: serverTime),
            try window(usage["monthly"], label: "Monthly", periodMs: MetricPeriod.monthMs, serverTime: serverTime)
        ]
    }

    /// The upstream error discriminator (`AuthError`, `EntitlementError`, …), when the body is the
    /// documented `{ type, error: { type, message } }` shape. `nil` for HTML/Cloudflare/empty bodies.
    static func errorType(in response: HTTPResponse) -> String? {
        guard let body = ProviderParse.jsonObject(response.body),
              let error = body["error"] as? [String: Any],
              let type = (error["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !type.isEmpty
        else { return nil }
        return type
    }

    /// Maps one usage window. For `isRollingSession`, a 0%-used window whose `resetsAt` sits one
    /// full period after `serverTime` is an untouched placeholder and clears `resetsAt` to `nil`
    /// ("Not started"). Rolling windows require a parseable `resetsAt`; weekly and monthly keep
    /// their meter and warn if `resetsAt` is missing.
    private static func window(
        _ raw: Any?,
        label: String,
        periodMs: Int,
        serverTime: ClosedRange<Date>,
        isRollingSession: Bool = false
    ) throws -> MetricLine {
        guard let object = raw as? [String: Any],
              let percent = ProviderParse.number(object["percent"])
        else {
            throw OpenCodeUsageError.invalidResponse
        }
        let used = ProviderParse.clampPercent(percent)
        var resetsAt = (object["resetsAt"] as? String).flatMap(RunwayISO8601.date(from:))
        if isRollingSession {
            guard let reportedReset = resetsAt else { throw OpenCodeUsageError.invalidResponse }
            // The placeholder is the server's clock plus one period, so it implies when the server
            // answered. It is the placeholder when that instant fits `serverTime`.
            let impliedServerTime = reportedReset.addingTimeInterval(-TimeInterval(periodMs) / 1000)
            let earliest = serverTime.lowerBound.addingTimeInterval(-placeholderResetTolerance)
            let latest = serverTime.upperBound.addingTimeInterval(placeholderResetTolerance)
            if used == 0, impliedServerTime >= earliest, impliedServerTime <= latest {
                resetsAt = nil
            }
        } else if resetsAt == nil {
            AppLog.warn(
                LogTag.plugin("opencode"),
                "Go usage: \(label) window has no usable resetsAt; showing the meter without a countdown"
            )
        }
        return .progress(
            label: label,
            used: used,
            limit: 100,
            format: .percent,
            resetsAt: resetsAt,
            periodDurationMs: periodMs
        )
    }
}
