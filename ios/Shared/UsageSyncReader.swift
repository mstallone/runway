import CloudKit
import Foundation
import os

/// One synced device with a readable snapshot. Combined usage includes histories independently.
struct DeviceUsage: Identifiable {
    var snapshot: SnapshotDocument

    var id: String { snapshot.deviceID }
}

/// Cross-device spend summary computed by day-summing every device's history payload — the same
/// additive model the Mac uses (each Mac's history covers only usage produced on that Mac).
struct CombinedUsage {
    struct Day: Identifiable {
        var date: String
        var tokens: Int
        var cost: Double?

        var id: String { date }
    }

    static let empty = CombinedUsage(today: nil, yesterday: nil, last30Cost: nil, last30Tokens: 0, trend: [])

    /// The local day used to build the window, even when Today has no usage.
    private(set) var dayKey: String?
    fileprivate var histories: [HistoryDocument] = []
    var today: Day?
    var yesterday: Day?
    var last30Cost: Double?
    var last30Tokens: Int
    var trend: [Day]
    /// Models some Mac couldn't price inside the window — their spend is missing from the totals.
    var unknownModels: [String] = []

    mutating func reanchor(to now: Date) {
        guard let dayKey, dayKey != UsageSyncReader.dayKeyFormatter().string(from: now) else { return }
        self = UsageSyncReader.combine(histories, now: now)
    }

    /// Whether anything in the window deserves the combined section: usage, cost, or a warning.
    var hasData: Bool {
        !trend.isEmpty || !unknownModels.isEmpty || last30Cost != nil || last30Tokens > 0
    }
}

/// Stateless read-only consumer of Runway's private CloudKit database, shared by the app and the
/// widget extension. Mirrors the Mac's transport exactly: fetch every record in the `UsageHistory`
/// zone from a nil change token and rebuild from scratch — nothing here ever writes, so the Macs'
/// single-writer-per-record invariant is preserved.
struct UsageSyncReader: Sendable {
    static let zoneName = "UsageHistory"
    /// Only the two usage fields are needed to rebuild the dashboard offline.
    struct Payload: Codable, Sendable {
        let name: String
        let history: Data?
        let snapshot: Data?
    }

    #if DEBUG
    static let containerID = "iCloud.com.mattstallone.runway.dev"
    #else
    static let containerID = "iCloud.com.mattstallone.runway"
    #endif

    /// Everything one full fetch yields. `unreadableNotice` is non-nil when any payload had to be
    /// skipped — a newer schema must say "update", never silently drop a device.
    struct FetchResult {
        var payloads: [Payload] = []
        var devices: [DeviceUsage] = []
        var combined = CombinedUsage.empty
        var unreadableNotice: String?
        /// How many history payloads specifically were skipped. `combined` is built from
        /// histories alone, so only these make its totals undercount — an unreadable snapshot
        /// (counted in `unreadableNotice` for the app's device sections) does not.
        var unreadableHistories = 0
        /// How many history payloads decoded — evidence a Mac has synced even when no snapshot
        /// decoded (`devices` requires a readable snapshot, so it can be empty regardless).
        var historyCount: Int { combined.histories.count }
    }

    private let log: Logger

    init(logCategory: String = "sync") {
        log = Logger(subsystem: "com.mattstallone.runway.mobile", category: logCategory)
    }

    /// The iCloud account's local identity token, archived for comparison and storage. Nil when
    /// the system can't identify the account — callers treat that as "unverifiable: don't cache".
    static func currentAccountToken() -> Data? {
        guard let token = FileManager.default.ubiquityIdentityToken else { return nil }
        return try? NSKeyedArchiver.archivedData(withRootObject: token, requiringSecureCoding: true)
    }

    func accountStatus() async throws -> CKAccountStatus {
        try await CKContainer(identifier: Self.containerID).accountStatus()
    }

    /// Only `.noAccount` means "sign in" — the other statuses need their own recovery advice.
    static func accountMessage(for status: CKAccountStatus) -> String? {
        switch status {
        case .available: nil
        case .noAccount: "Sign into iCloud on this device to see your usage."
        case .restricted: "iCloud access is restricted on this device (Screen Time or a profile)."
        case .temporarilyUnavailable: "iCloud is temporarily unavailable. Try again in a moment."
        case .couldNotDetermine: "Couldn’t determine iCloud status. Try again."
        @unknown default: "iCloud isn’t available right now."
        }
    }

    /// Full fetch, decode, and combine. A missing zone (no Mac has published yet, or the user
    /// deleted Runway's iCloud data) is an empty result, not an error.
    func fetchUsage(now: Date = Date()) async throws -> FetchResult {
        let container = CKContainer(identifier: Self.containerID)
        do {
            let records = try await fetchAllRecords(in: container.privateCloudDatabase)
            return apply(records, now: now)
        } catch let error as CKError where error.code == .zoneNotFound || error.code == .userDeletedZone {
            return FetchResult()
        }
    }

    private func fetchAllRecords(in database: CKDatabase) async throws -> [Payload] {
        let zoneID = CKRecordZone.ID(zoneName: Self.zoneName, ownerName: CKCurrentUserDefaultName)
        var records: [Payload] = []
        var token: CKServerChangeToken?
        while true {
            let changes = try await database.recordZoneChanges(inZoneWith: zoneID, since: token)
            for (_, result) in changes.modificationResultsByID {
                let record = try result.get().record
                records.append(Payload(name: record.recordID.recordName, history: record["history"] as? Data,
                                       snapshot: record["snapshot"] as? Data))
            }
            token = changes.changeToken
            if !changes.moreComing { break }
        }
        return records
    }

    /// Decodes one payload field, logging the concrete failure (record + error) so wire drift is
    /// diagnosable locally while the UI keeps its friendly aggregate notice.
    private func decodePayload<T: Decodable>(_ type: T.Type, data: Data?, name: String, key: String, decoder: JSONDecoder) -> T? {
        guard let data else {
            log.warning("record \(name, privacy: .public) has no \(key, privacy: .public) payload")
            return nil
        }
        do {
            return try decoder.decode(T.self, from: data)
        } catch {
            log.warning("record \(name, privacy: .public) \(key, privacy: .public) payload undecodable: \(String(describing: error), privacy: .public)")
            return nil
        }
    }

    /// Rebuilds display state and attaches a user-facing notice when any payload was unreadable.
    /// A skipped payload is never silent: a newer schema on one Mac must say "update", not quietly
    /// drop that device (or undercount "Across Your Macs" when only its history payload is newer).
    func apply(_ records: [Payload], now: Date) -> FetchResult {
        let decoder = SyncWire.decoder()
        var loaded: [DeviceUsage] = []
        var histories: [HistoryDocument] = []
        var unreadableHistories = 0
        var unreadableSnapshots = 0
        for record in records {
            // The two payloads are independent: a device whose snapshot is newer than this app
            // can read must still contribute its valid history to the combined totals (and vice
            // versa). Each unreadable half counts toward the update notice on its own — Macs
            // always write both, even when the history has no providers. The kinds are tracked
            // separately: only missing histories undercount the combined totals.
            let history = validatedHistory(from: record, decoder: decoder)
            if let history { histories.append(history) } else { unreadableHistories += 1 }
            if let snapshot = decodePayload(SnapshotDocument.self, data: record.snapshot, name: record.name, key: "snapshot", decoder: decoder),
               SyncWire.snapshotSchemas.contains(snapshot.schema) {
                loaded.append(DeviceUsage(snapshot: snapshot))
            } else {
                unreadableSnapshots += 1
            }
        }
        let unreadable = unreadableHistories + unreadableSnapshots
        let notice = unreadable == 0 ? nil :
            "Some synced usage couldn’t be read (\(unreadable) newer or invalid \(unreadable == 1 ? "entry" : "entries")). Update Runway on your Macs and iPhone."
        return FetchResult(
            payloads: records,
            devices: loaded.sorted { $0.snapshot.updatedAt > $1.snapshot.updatedAt },
            combined: Self.combine(histories, now: now),
            unreadableNotice: notice,
            unreadableHistories: unreadableHistories
        )
    }

    /// Decodes and semantically validates a history payload. Mirrors the Mac's
    /// `UsageHistoryDocument.validate()` for the fields this app consumes: duplicate days,
    /// negative or non-finite values, and malformed day keys count as unreadable rather than
    /// feeding `combine` confident wrong totals.
    private func validatedHistory(from record: Payload, decoder: JSONDecoder) -> HistoryDocument? {
        guard let decoded = decodePayload(HistoryDocument.self, data: record.history, name: record.name, key: "history", decoder: decoder),
              SyncWire.historySchemas.contains(decoded.schema)
        else { return nil }
        guard Self.isValid(decoded) else {
            log.warning("record \(record.name, privacy: .public) history payload semantically invalid")
            return nil
        }
        return decoded
    }

    private static func isValid(_ history: HistoryDocument) -> Bool {
        for provider in history.providers.values {
            var seenDays: Set<String> = []
            for day in provider.series.daily {
                guard isDayKey(day.date),
                      seenDays.insert(day.date).inserted,
                      day.totalTokens >= 0,
                      day.costUSD.map({ $0.isFinite && $0 >= 0 }) ?? true
                else { return false }
            }
            for day in (provider.unknownModelsByDay ?? [:]).keys where !isDayKey(day) {
                return false
            }
        }
        return true
    }

    /// Mirrors the Mac validator: shape plus real Gregorian month/day ranges, so an impossible
    /// date ("2026-99-99") counts as unreadable instead of silently missing the window.
    private static func isDayKey(_ value: String) -> Bool {
        let parts = value.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month)
        else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let monthDate = calendar.date(from: DateComponents(year: year, month: month, day: 1)),
              let dayRange = calendar.range(of: .day, in: .month, for: monthDate)
        else { return false }
        return dayRange.contains(day)
    }

    /// Wire day keys are Gregorian with Latin digits regardless of device settings; only the
    /// time zone stays local so "today" matches the user's day boundary.
    static var wireCalendar: Calendar { Calendar(identifier: .gregorian) }

    static func dayKeyFormatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.calendar = wireCalendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        return formatter
    }

    /// Day-sums every device's series inside the Mac's 30-day window (today + 30 previous days).
    fileprivate static func combine(_ histories: [HistoryDocument], now: Date) -> CombinedUsage {
        let calendar = wireCalendar
        let formatter = dayKeyFormatter()
        let todayKey = formatter.string(from: now)
        let yesterdayKey = calendar.date(byAdding: .day, value: -1, to: now).map(formatter.string(from:))
        let orderedWindow: [String] = (0...30).reversed().compactMap { offset in
            calendar.date(byAdding: .day, value: -offset, to: now).map(formatter.string(from:))
        }
        let window = Set(orderedWindow)

        var tokens: [String: Int] = [:]
        var cost: [String: Double] = [:]
        var sawCost: Set<String> = []
        var unknownModels: Set<String> = []
        for document in histories {
            for history in document.providers.values {
                for (day, names) in history.unknownModelsByDay ?? [:] where window.contains(day) {
                    unknownModels.formUnion(names)
                }
                for day in history.series.daily where window.contains(day.date) {
                    // A zero row is "no usage", not a known $0.00 — mirror the Mac's hasUsage rule.
                    guard day.totalTokens > 0 || (day.costUSD ?? 0) > 0 else { continue }
                    tokens[day.date, default: 0] += day.totalTokens
                    if let dayCost = day.costUSD {
                        cost[day.date, default: 0] += dayCost
                        sawCost.insert(day.date)
                    }
                }
            }
        }

        func day(_ key: String?) -> CombinedUsage.Day? {
            guard let key, let dayTokens = tokens[key] else { return nil }
            return CombinedUsage.Day(date: key, tokens: dayTokens, cost: sawCost.contains(key) ? cost[key] : nil)
        }

        // Zero-fill the full window (like the Mac's trend) so the index-plotted bars keep real
        // spacing — otherwise nonconsecutive usage days would render adjacent. A cost-only window
        // (every token count zero) gets no token chart at all rather than 31 invisible bars.
        let trend = !tokens.values.contains(where: { $0 > 0 }) ? [] : orderedWindow.map { key in
            CombinedUsage.Day(date: key, tokens: tokens[key] ?? 0, cost: sawCost.contains(key) ? cost[key] : nil)
        }
        return CombinedUsage(
            dayKey: todayKey,
            histories: histories,
            today: day(todayKey),
            yesterday: day(yesterdayKey),
            last30Cost: sawCost.isEmpty ? nil : cost.values.reduce(0, +),
            last30Tokens: tokens.values.reduce(0, +),
            trend: trend,
            unknownModels: unknownModels.sorted()
        )
    }
}
