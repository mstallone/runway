import CloudKit
import Foundation
import Observation
import WidgetKit
import os

/// The app's observable face over `UsageSyncReader` (the CloudKit fetch/combine logic shared with
/// the widget extension): it owns refresh lifecycle, error copy, and iCloud account-change safety.
@MainActor
@Observable
final class UsageCloudModel {
    private(set) var devices: [DeviceUsage] = []
    private(set) var combined = CombinedUsage.empty
    private var isLoading = false
    private(set) var lastError: String?
    private(set) var cachedAt: Date?
    private(set) var hasDashboard = false
    private let cache = DashboardCache()
    private var accountToken: Data?
    /// Bumped when the iCloud account changes; a refresh only publishes results if its starting
    /// generation still matches, so an old account's slow fetch can't restore cleared data.
    private var generation = 0

    private let reader = UsageSyncReader()
    private let log = Logger(subsystem: "com.mattstallone.runway.mobile", category: "sync")

    init() {
        // An iCloud account switch must never leave the previous account's private usage on
        // screen — clear before the new account's first fetch, which may itself fail.
        NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Invalidate any fetch already in flight for the old account: its results must
                // never repopulate what this clear removes.
                self.generation += 1
                self.clearLoadedState()
                await self.cache.clear()
                await self.refresh()
            }
        }
    }

    private func clearLoadedState() {
        lastError = nil
        cachedAt = nil
        hasDashboard = false
        devices = []
        combined = .empty
    }

    private func display(_ result: UsageSyncReader.FetchResult, cachedAt: Date? = nil) {
        devices = result.devices
        combined = result.combined
        combined.reanchor(to: Date())
        lastError = result.unreadableNotice
        self.cachedAt = cachedAt
        hasDashboard = true
    }

    func refresh() async {
        // A foreground refresh can arrive while yesterday’s iCloud request is still running.
        combined.reanchor(to: Date())
        guard !isLoading else { return }
        isLoading = true
        let startGeneration = generation
        let shouldReloadWidgets = await performRefresh(startGeneration)
        isLoading = false
        if startGeneration != generation {
            // The account changed while this fetch was in flight: its results were discarded and
            // the change handler's own refresh() bailed on isLoading — fetch the new account now.
            await refresh()
            return
        }
        // The widgets render the same synced data with their own budgeted refresh cadence; nudge
        // them only when the app just pulled fresher state or cleared for an unavailable account.
        if shouldReloadWidgets {
            WidgetCenter.shared.reloadAllTimelines()
        }
    }

    private func performRefresh(_ startGeneration: Int) async -> Bool {
        let account = UsageSyncReader.currentAccountToken()
        if account != accountToken {
            clearLoadedState()
            accountToken = account
        }

        // The account-change notification can arrive after a fetch completes or fails.
        func isCurrent() -> Bool {
            guard startGeneration == generation else { return false }
            guard account == UsageSyncReader.currentAccountToken() else {
                generation += 1
                clearLoadedState()
                return false
            }
            return true
        }

        if !hasDashboard {
            let cached = await cache.load(account: account)
            guard isCurrent() else { return false }
            if let (result, date) = cached {
                display(result, cachedAt: date)
            }
        }
        do {
            let status = try await reader.accountStatus()
            guard isCurrent() else { return false }
            if let message = UsageSyncReader.accountMessage(for: status) {
                // The account is gone or unreachable: the prior account's private usage must not
                // keep rendering beneath the notice.
                clearLoadedState()
                lastError = message
                await cache.clear()
                return true
            }
            let result = try await reader.fetchUsage()
            guard isCurrent() else { return false }
            display(result)
            await cache.save(result.payloads, account: account, fetchedAt: Date())
            return true
        } catch {
            log.error("CloudKit refresh failed: \(String(describing: error), privacy: .public)")
            guard isCurrent() else { return false }
            lastError = error.localizedDescription
            return false
        }
    }
}
