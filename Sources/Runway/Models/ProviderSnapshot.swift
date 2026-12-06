import Foundation

/// Latest normalized output for one provider refresh.
struct ProviderSnapshot: Hashable, Sendable, Codable {
    let providerID: String
    /// Derived card title at refresh time (custom renames are never persisted into the cache or
    /// iCloud; CLI/API surfaces resolve them live against the account registry).
    var displayName: String
    var plan: String?
    var lines: [MetricLine]
    /// Row titles overridden for this reading, keyed by metric line label. Optional for cached snapshots.
    var lineTitles: [String: String]?
    var refreshedAt: Date
    /// Raw normalized daily history used to build spend rows. This always belongs to this Mac; peer
    /// history is combined only in the in-memory rendered view and is never written into the cache.
    var usageHistory: ProviderUsageHistory?
    /// The metrics that apply to the account represented by this snapshot. `nil` preserves the
    /// provider's traditional behavior (every declared descriptor is applicable); a non-nil set lets
    /// account-type-aware providers hide rows the upstream service does not offer for this plan,
    /// instead of presenting those rows as misleading "No data" placeholders.
    var applicableMetricIDs: Set<String>?
    /// A soft, non-blocking notice carried on a *successful* snapshot — e.g. Claude's "Re-login for live
    /// usage" when the saved login lacks the `user:profile` scope. The refresh succeeded and partial data
    /// (spend tiles) still loads, so this surfaces as the provider header's amber triangle rather than
    /// blanking the provider. Cached with the snapshot; cleared on the next refresh when the condition resolves.
    var warning: String?
    /// User action for `warning`: `.refresh` makes the header triangle a retry button (default when
    /// `nil` in cached/synced payloads); `.wait` keeps it inert (e.g., during a rate limit).
    enum WarningAction: String, Hashable, Sendable, Codable {
        case refresh
        case wait
    }
    var warningAction: WarningAction?

    /// Whether `warning` is a neutral Connect prompt rather than a warning (`nil` decodes as `false`
    /// for compatibility with cached/synced snapshots).
    var warningIsConnectPrompt: Bool?
    /// Whether `warning` should replace empty bounded rows with a failure-style card notice.
    /// Defaults to `true` (`nil` reads as `true`) so auth/fetch/rate-limit warnings keep replacing
    /// empty rows; informational notices like pending local history set `false`.
    var warningReplacesEmptyRows: Bool?
    /// True: login unusable. False: a successful refresh verified it. Nil: unverified, such as
    /// local-only history after a network failure, or a snapshot from an older app version.
    var loginRequired: Bool?

    /// `warningAction` with its default applied — see the property.
    var resolvedWarningAction: WarningAction { warningAction ?? .refresh }

    init(
        providerID: String,
        displayName: String,
        plan: String? = nil,
        lines: [MetricLine],
        lineTitles: [String: String]? = nil,
        refreshedAt: Date = Date(),
        usageHistory: ProviderUsageHistory? = nil,
        applicableMetricIDs: Set<String>? = nil,
        warning: String? = nil,
        warningAction: WarningAction? = nil,
        warningIsConnectPrompt: Bool? = nil,
        warningReplacesEmptyRows: Bool? = nil,
        loginRequired: Bool? = false
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.plan = plan
        self.lines = lines
        self.lineTitles = lineTitles?.isEmpty == true ? nil : lineTitles
        self.refreshedAt = refreshedAt
        self.usageHistory = usageHistory
        self.applicableMetricIDs = applicableMetricIDs
        self.warning = warning
        self.warningAction = warningAction
        self.warningIsConnectPrompt = warningIsConnectPrompt
        self.warningReplacesEmptyRows = warningReplacesEmptyRows
        self.loginRequired = loginRequired
    }

    func line(label: String) -> MetricLine? {
        lines.first { $0.label == label }
    }

    /// The success-path counterpart to `error(provider:message:)`: derives `providerID`/`displayName`
    /// from the provider so every runtime builds its snapshot the same way (`refreshedAt` is required
    /// so each call passes its own `now()`).
    static func make(
        provider: Provider,
        plan: String?,
        lines: [MetricLine],
        lineTitles: [String: String]? = nil,
        refreshedAt: Date,
        usageHistory: ProviderUsageHistory? = nil,
        applicableMetricIDs: Set<String>? = nil,
        warning: String? = nil,
        warningAction: WarningAction? = nil,
        warningIsConnectPrompt: Bool? = nil,
        warningReplacesEmptyRows: Bool? = nil,
        loginRequired: Bool? = false
    ) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            plan: plan,
            lines: lines,
            lineTitles: lineTitles,
            refreshedAt: refreshedAt,
            usageHistory: usageHistory,
            applicableMetricIDs: applicableMetricIDs,
            warning: warning,
            warningAction: warningAction,
            warningIsConnectPrompt: warningIsConnectPrompt,
            warningReplacesEmptyRows: warningReplacesEmptyRows,
            loginRequired: loginRequired
        )
    }

    /// Build an error snapshot straight from a caught error, preserving its user-facing
    /// `localizedDescription`. Preferred over `error(provider:message:)` wherever an `Error` is in hand.
    static func error(provider: Provider, error: Error) -> ProviderSnapshot {
        var snapshot = Self.error(provider: provider, message: error.localizedDescription)
        snapshot.loginRequired = ProviderLoginStatus.requirement(after: error)
        return snapshot
    }

    static func error(provider: Provider, message: String) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [.badge(label: MetricLine.errorBadgeLabel, text: message, colorHex: "#EF4444")],
            loginRequired: nil
        )
    }

    /// The neutral counterpart to `error(provider:error:)`: a credential exists on the machine but
    /// hasn't been loaded into this process yet, and only an explicit user action may read it.
    /// Nothing is broken and nothing was denied — the dashboard renders this as a Connect
    /// affordance, not a warning. It still travels the failed-refresh path so last-good data stays
    /// on screen and the prompt is never cached as data.
    static func connectPrompt(provider: Provider, error: Error) -> ProviderSnapshot {
        ProviderSnapshot(
            providerID: provider.id,
            displayName: provider.displayName,
            lines: [.badge(label: MetricLine.connectBadgeLabel, text: error.localizedDescription)],
            loginRequired: true
        )
    }
}
