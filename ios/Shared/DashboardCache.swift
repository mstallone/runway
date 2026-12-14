import Foundation
import os

/// The app's last sync. Replay the original payloads so day boundaries and schema checks
/// are identical to a live refresh. The cache directory is local and excluded from backups.
actor DashboardCache {
    private struct Entry: Codable {
        let account: Data
        let payloads: [UsageSyncReader.Payload]
        let fetchedAt: Date
    }

    private let url: URL
    private let log = Logger(subsystem: "com.mattstallone.runway.mobile", category: "sync")

    init(url: URL = URL.cachesDirectory.appending(path: "dashboard-\(UsageSyncReader.containerID)-v1.plist")) {
        self.url = url
    }

    func load(account: Data?, now: Date = Date()) -> (UsageSyncReader.FetchResult, Date)? {
        do {
            let entry = try PropertyListDecoder().decode(Entry.self, from: Data(contentsOf: url))
            guard entry.account == account else {
                clear()
                return nil
            }
            return (UsageSyncReader().apply(entry.payloads, now: now), entry.fetchedAt)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            log.error("Cannot read dashboard cache: \(error)")
            clear()
            return nil
        }
    }

    func save(_ payloads: [UsageSyncReader.Payload], account: Data?, fetchedAt: Date) {
        guard let account, !payloads.isEmpty else {
            clear()
            return
        }
        do {
            let data = try PropertyListEncoder().encode(Entry(account: account, payloads: payloads, fetchedAt: fetchedAt))
            try data.write(to: url, options: [.atomic, .completeFileProtection])
        } catch {
            log.error("Cannot save dashboard cache: \(error)")
            clear()
        }
    }

    func clear() {
        do {
            try FileManager.default.removeItem(at: url)
        } catch CocoaError.fileNoSuchFile {
            return
        } catch {
            log.error("Cannot remove dashboard cache: \(error)")
        }
    }
}
