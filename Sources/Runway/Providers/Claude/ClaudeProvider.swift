import Foundation

@MainActor
final class ClaudeProvider: ProviderRuntime {
    /// The default card's identity. Extra account cards inject their own `Provider` with an
    /// `@`-suffixed id and an account-derived display name; everything else about the runtime is
    /// identical.
    static func makeProvider(id: String = "claude", displayName: String = "Claude") -> Provider {
        Provider(
            id: id,
            displayName: displayName,
            icon: .providerMark("claude"),
            links: [
                .init(label: "Status", url: "https://status.anthropic.com/"),
                .init(label: "Dashboard", url: "https://claude.ai/settings/usage")
            ]
        )
    }

    let provider: Provider

    let authStore: ClaudeAuthStore
    let usageClient: ClaudeUsageClient
    let logUsageScanner: ClaudeLogUsageScanner
    let tokenRenewal: ClaudeTokenRenewal
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing

    /// Per-store backoff after a failed renewal attempt (`invalid_grant`, network failure), so an
    /// unrecoverable chain doesn't get a token-endpoint call every 5-minute cycle.
    private var tokenRenewalCooldownUntil: [String: Date] = [:]

    /// Last-good live usage, the rate-limit cooldown, and the launch-cached limits that stand in
    /// for last-good usage on a relaunch's first 429.
    private var liveUsageCache = ClaudeLiveUsageCache()
    /// The account the state file named for the login behind the snapshot this refresh returns
    /// (its limits, or just its plan badge), so the cache entry is stamped with that account. `nil`
    /// when the pass read none for that login: no login, or one the state file does not describe.
    private(set) var snapshotAccountIdentityKey: String?

    init(
        provider: Provider = ClaudeProvider.makeProvider(),
        authStore: ClaudeAuthStore = ClaudeAuthStore(),
        usageClient: ClaudeUsageClient = ClaudeUsageClient(),
        logUsageScanner: ClaudeLogUsageScanner = ClaudeLogUsageScanner(),
        tokenRenewal: ClaudeTokenRenewal = ClaudeTokenRenewal(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = ModelPricingStore.livePricing
    ) {
        self.provider = provider
        self.authStore = authStore
        self.usageClient = usageClient
        self.logUsageScanner = logUsageScanner
        self.tokenRenewal = tokenRenewal
        self.now = now
        self.pricing = pricing
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "\(provider.id).session", provider: provider, title: "Session", sessionStartSignal: .zeroUsage)
                .exportingLimit("session", unit: "percent"),
            .percent(id: "\(provider.id).weekly", provider: provider, title: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .percent(id: "\(provider.id).sonnet", provider: provider, title: "Sonnet")
                .exportingLimit("sonnet", unit: "percent"),
            .percent(id: "\(provider.id).fable", provider: provider, title: "Fable")
                .exportingLimit("fable", unit: "percent"),
            .boundedDollars(id: "\(provider.id).extra", provider: provider, title: "Extra Usage", metricLabel: "Extra usage spent", limit: 100, valueWord: "spent")
                .exportingLimit("extraUsage", unit: "usd", source: .progressOrValue(kind: .dollars)),
            // Anthropic's one-off usage-limit reset grants (`cedar_ember`), shown read-only in the same
            // resets popover as Codex and Grok. Seeded On Demand and unpinned in `DefaultLayout`.
            .values(id: "\(provider.id).rateLimitResets", provider: provider, title: "Rate Limit Resets", metricLabel: ClaudeUsageMapper.resetGrantsLabel, traySuffix: "resets", showsResetExpiries: true)
                .exportingLimit("rateLimitResets", kind: .balance, unit: "resets", source: .value(kind: .count, label: "available")),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .machineLocal,
                    estimatedCost: true,
                    sourceNote: "From your Claude usage history (estimated)"
                )
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func adoptLaunchSnapshot(_ snapshot: ProviderSnapshot, producedByIdentityKey identityKey: String) {
        liveUsageCache.holdLaunchSnapshot(snapshot, producedByIdentityKey: identityKey)
    }

    func hasLocalCredentials() async -> Bool {
        // Detection validates local files, environment, Keychain attributes, and Desktop material with
        // Keychain interaction forbidden. It can never raise a launch-time password dialog.
        await loadOffMainActor { [authStore] in authStore.hasCredentialFootprint() }
    }

    func refresh() async -> ProviderSnapshot {
        snapshotAccountIdentityKey = nil
        return await refresh(forceDesktopFallback: false, previousFallbackError: nil)
    }

    private func refresh(
        forceDesktopFallback: Bool,
        previousFallbackError: ClaudeAuthError?
    ) async -> ProviderSnapshot {
        let allowInteraction = ProviderRefreshContext.isManual
        let credentialLoad = await loadOffMainActor { [authStore] in
            authStore.loadCredentialSet(
                allowKeychainInteraction: allowInteraction,
                allowDesktopInteraction: allowInteraction,
                forceDesktopFallback: forceDesktopFallback
            )
        }
        let storedCandidates = credentialLoad.candidates
        let candidates = storedCandidates.filter {
            $0.hasUsableAccessToken && (!forceDesktopFallback || $0.source == .desktop)
        }
        // Keychain is Claude Code's source of truth on macOS. If its item cannot be read — or its
        // existence cannot be determined — never publish a lower-priority file/Desktop/environment
        // login that may be stale or belong to another account. Automatic refresh remains
        // non-interactive; a manual refresh performs the explicit in-process approval read.
        switch credentialLoad.keychainAccessStatus {
        case .connectRequired:
            // The login exists but hasn't been loaded this process. Nothing is wrong — offer the
            // neutral Connect affordance instead of a warning.
            return ProviderSnapshot.connectPrompt(provider: provider, error: ClaudeAuthError.codeConnectRequired)
        case .permissionDenied:
            return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.codePermissionDenied)
        case .unavailable:
            return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.codeCredentialsUnavailable)
        case .resolved:
            break
        }
        if forceDesktopFallback {
            switch credentialLoad.desktopStatus {
            case .connectRequired:
                return ProviderSnapshot.connectPrompt(provider: provider, error: ClaudeAuthError.desktopConnectRequired)
            case .permissionRequired:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopPermissionDenied)
            case .stale, .invalid, .notFound:
                if let previousFallbackError {
                    return await failureSnapshot(
                        previousFallbackError,
                        renewalState: storedCandidates.first(where: \.hasUsableAccessToken)
                    )
                }
            case .notChecked, .available:
                break
            }
        }
        let hasLiveUsageCandidate = candidates.contains {
            authStore.liveUsageAvailability($0) == .available
        }
        let desktopFallbackWarning: (message: String, isConnectPrompt: Bool)? = if !hasLiveUsageCandidate {
            switch credentialLoad.desktopStatus {
            case .connectRequired:
                (ClaudeAuthError.desktopConnectRequired.localizedDescription, true)
            case .permissionRequired:
                (ClaudeAuthError.desktopPermissionDenied.localizedDescription, false)
            case .stale:
                (ClaudeAuthError.desktopTokenExpired.localizedDescription, false)
            case .invalid:
                (ClaudeAuthError.desktopCredentialsUnavailable.localizedDescription, false)
            case .notChecked, .notFound, .available:
                nil
            }
        } else {
            nil
        }
        guard !candidates.isEmpty else {
            switch credentialLoad.desktopStatus {
            case .connectRequired:
                return ProviderSnapshot.connectPrompt(provider: provider, error: ClaudeAuthError.desktopConnectRequired)
            case .permissionRequired:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopPermissionDenied)
            case .stale:
                // A Desktop-only login whose cached token lapsed: same renewal treatment as a lapsed
                // CLI login (Desktop's loader returns no credential state for a stale entry).
                return await failureSnapshot(.desktopTokenExpired, renewalState: nil)
            case .invalid:
                return ProviderSnapshot.error(provider: provider, error: ClaudeAuthError.desktopCredentialsUnavailable)
            case .notChecked, .notFound, .available:
                break
            }
            AppLog.info(LogTag.auth("claude"), "no access token, not logged in")
            return await unauthenticatedLocalUsageSnapshot()
        }

        // Per-source diagnostics at info level (token-free: source kind + expired boolean) so a
        // "token expired" report is diagnosable from a default log without a debug build.
        let sources = candidates.map { $0.diagnosticsLabel(now: now()) }.joined(separator: ", ")
        AppLog.info(LogTag.plugin("claude"), "refresh start (\(candidates.count) source\(candidates.count == 1 ? "" : "s"): \(sources))")
        let start = Date()
        // Probe each credential source in keychain-before-file order. An auth-expiry failure on one source (a
        // stale/locked-out token that an external `claude` re-login replaced in another source) falls
        // through to the next rather than failing the whole refresh; any non-auth error (rate limit,
        // request/transport failure) surfaces immediately so a real outage is never masked as a retry.
        var lastFallbackError: ClaudeAuthError?
        for state in candidates {
            // The environment token cannot read subscription usage. If a CLI login was rejected, try
            // Desktop before this spend-only fallback can turn the refresh into a false success.
            if !forceDesktopFallback,
               lastFallbackError != nil,
               credentialLoad.desktopStatus == .notChecked,
               authStore.liveUsageAvailability(state) == .inferenceOnlyToken
            {
                return await refresh(forceDesktopFallback: true, previousFallbackError: lastFallbackError)
            }
            do {
                let snapshot = try await probe(state: state, fallbackWarning: desktopFallbackWarning)
                AppLog.info(LogTag.plugin("claude"), "refresh end (\(Int(Date().timeIntervalSince(start) * 1000))ms)")
                return snapshot
            } catch let error as ClaudeAuthError where error.allowsAuthFallback {
                AppLog.warn(LogTag.auth("claude"), "\(state.source.label) failed (\(error)); falling back to next source if any")
                lastFallbackError = error
                continue
            } catch {
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        }
        if !forceDesktopFallback,
           lastFallbackError != nil,
           credentialLoad.desktopStatus == .notChecked
        {
            AppLog.info(LogTag.auth("claude"), "stored Claude login failed; trying Claude Desktop")
            return await refresh(forceDesktopFallback: true, previousFallbackError: lastFallbackError)
        }
        return await failureSnapshot(
            lastFallbackError ?? ClaudeAuthError.notLoggedIn,
            renewalState: candidates.first
        )
    }

    /// API-key-only (or otherwise unauthenticated) installs still have local session logs. Serve those
    /// spend tiles under the existing Not logged in notice when they contain usage; otherwise keep the
    /// hard error card so an empty machine does not grow a blank Claude card.
    private func unauthenticatedLocalUsageSnapshot() async -> ProviderSnapshot {
        let error = ClaudeAuthError.notLoggedIn
        snapshotAccountIdentityKey = nil
        let snapshot = await localUsageSnapshot(
            mapped: ClaudeMappedUsage(plan: nil, lines: []),
            warning: error.localizedDescription,
            loginRequired: true
        )
        let hasLocalUsage = snapshot.usageHistory?.series.daily.contains {
            $0.totalTokens > 0 || ($0.costUSD ?? 0) > 0
        } == true
        guard hasLocalUsage else {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
        return snapshot
    }

    /// Terminal failure handling: a lapsed login (`isLoginRenewal`) degrades to the local spend tiles
    /// under a renewal notice — the data is still trustworthy and the fix belongs to the owning Claude
    /// app — while every other failure stays a hard error card. `renewalState` only feeds the plan
    /// badge; a stale Desktop-only login has none and still degrades.
    private func failureSnapshot(
        _ error: ClaudeAuthError,
        renewalState: ClaudeCredentialState?
    ) async -> ProviderSnapshot {
        guard error.isLoginRenewal else {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
        AppLog.info(LogTag.auth("claude"), "login needs renewal; serving local usage with a renewal notice")
        snapshotAccountIdentityKey = renewalState?.stateFileIdentityKey
        let mapped = ClaudeMappedUsage(
            plan: renewalState.flatMap {
                ClaudeUsageMapper.formatPlan(
                    subscriptionType: $0.displayOAuth.subscriptionType,
                    rateLimitTier: $0.displayOAuth.rateLimitTier
                )
            },
            lines: []
        )
        return await localUsageSnapshot(mapped: mapped, warning: error.localizedDescription, loginRequired: true)
    }

    private func probe(
        state: ClaudeCredentialState,
        fallbackWarning: (message: String, isConnectPrompt: Bool)?
    ) async throws -> ProviderSnapshot {
        var mapped = ClaudeMappedUsage(
            plan: ClaudeUsageMapper.formatPlan(
                subscriptionType: state.displayOAuth.subscriptionType,
                rateLimitTier: state.displayOAuth.rateLimitTier
            ),
            lines: []
        )

        snapshotAccountIdentityKey = state.stateFileIdentityKey
        var warning: String?
        var loginRequired: Bool?
        // Everything below is a "fix this, then refresh" notice; only the rate-limited fetch overrides it.
        var warningAction = ProviderSnapshot.WarningAction.refresh
        switch authStore.liveUsageAvailability(state) {
        case .available:
            mapped = try await fetchLiveUsage(state: state)
            // Carried limits keep the account they were fetched under.
            snapshotAccountIdentityKey = mapped.limitsIdentityKey ?? state.stateFileIdentityKey
            // A rate-limited fetch rides its "Updates blocked by Anthropic" notice on the mapped usage so
            // it reaches the header triangle even when the badge/note lines aren't in the user's layout.
            warning = mapped.warning
            warningAction = mapped.warningAction
            loginRequired = warningAction == .wait ? nil : false
        case .missingProfileScope:
            // The login authenticates for inference but lacks the `user:profile` scope the usage endpoint
            // needs (typically a `claude setup-token` token). Don't leave the session/weekly bars silently
            // blank — log it for diagnosis and surface a provider header warning (the amber triangle, like
            // Z.ai's "no coding plan" notice) telling the user a re-login restores them. The local-log
            // spend tiles below are unaffected and still load.
            AppLog.warn(LogTag.plugin("claude"), "live usage unavailable: credential lacks the user:profile scope (inference-only token); re-login with `claude` to restore session/weekly limits")
            warning = ClaudeUsageMapper.missingProfileScopeWarning
            loginRequired = true
        case .inferenceOnlyToken:
            // An explicit CLAUDE_CODE_OAUTH_TOKEN is inference-only by design; nothing to fetch and nothing
            // to nag about — the spend tiles still load below.
            break
        }
        var warningIsConnectPrompt = false
        if let fallbackWarning {
            // The Desktop-login notice: the user renews (or connects) it, then refreshes —
            // actionable. A deferred Desktop read stays the neutral connect prompt here too.
            warning = fallbackWarning.message
            warningAction = .refresh
            warningIsConnectPrompt = fallbackWarning.isConnectPrompt
            if mapped.lines.isEmpty { loginRequired = true }
        }
        return await localUsageSnapshot(
            mapped: mapped,
            warning: warning,
            warningAction: warningAction,
            warningIsConnectPrompt: warningIsConnectPrompt,
            loginRequired: loginRequired
        )
    }

    /// Assembles the published snapshot from whatever live usage is available plus the always-local
    /// spend tiles and trend.
    private func localUsageSnapshot(
        mapped initialMapped: ClaudeMappedUsage,
        warning: String?,
        warningAction: ProviderSnapshot.WarningAction = .refresh,
        warningIsConnectPrompt: Bool = false,
        loginRequired: Bool? = nil
    ) async -> ProviderSnapshot {
        var mapped = initialMapped
        // Local spend tiles, scanned natively from Claude Code's session logs and priced through the
        // shared pricing store, merged with Claude usage that happened inside pi (attributed back here).
        // Both scans run on their scanner actors, off the main actor.
        let pricing = await pricing()
        let nativeScan = await logUsageScanner.scan(now: now(), pricing: pricing)
        let piScan = await PiUsageScanner.shared.scan(cardID: provider.id, now: now(), pricing: pricing)
        var usageHistory: ProviderUsageHistory?
        // Cancellation can land between the native and pi scans. Treat the pair as one unit so a
        // partial result cannot replace the last-good combined history in WidgetDataStore.
        if !Task.isCancelled, let scan = DailyUsageAccumulator.merged([nativeScan, piScan]) {
            let note = piScan == nil
                ? "From your Claude usage history (estimated)"
                : "From your Claude usage history and pi (estimated)"
            usageHistory = ProviderUsageHistory(
                series: scan.series,
                modelUsage: scan.modelUsage,
                unknownModelsByDay: scan.unknownModelsByDay
            )
            SpendTileMapper.appendTokenUsage(
                scan.series, to: &mapped.lines, now: now(),
                unknownModelsByDay: scan.unknownModelsByDay,
                modelUsage: scan.modelUsage,
                modelSourceNote: note
            )
            SpendTileMapper.appendUsageTrend(scan.series, to: &mapped.lines, now: now(), note: note)
        }

        MetricLine.appendNoDataIfNeeded(&mapped.lines)
        return ProviderSnapshot.make(
            provider: provider,
            plan: mapped.plan,
            lines: mapped.lines,
            // Limits carried through a rate limit keep the time they were fetched, so the card's
            // Outdated tag and every export report their real age.
            refreshedAt: mapped.limitsFetchedAt ?? now(),
            usageHistory: usageHistory,
            warning: warning,
            warningAction: warningAction,
            warningIsConnectPrompt: warningIsConnectPrompt,
            loginRequired: loginRequired
        )
    }

    /// Fetch live usage with the token exactly as Claude stored it. An expired token gets ONE
    /// guarded renewal attempt (see `ClaudeTokenRenewal`: reactive-only, write-back-verified,
    /// single-chain) — the discipline that keeps a second rotator from tripping the server's reuse
    /// detection. When renewal declines or fails, Runway reports that a `claude` login is needed,
    /// exactly as before.
    private func fetchLiveUsage(
        state: ClaudeCredentialState,
        allowRenewal: Bool = true
    ) async throws -> ClaudeMappedUsage {
        liveUsageCache.activate(for: state)

        // Inside an active rate-limit cooldown, skip the live call and serve the last-good usage so a
        // constantly-limited endpoint doesn't blank the dashboard (and we don't pile on more 429s).
        if let until = liveUsageCache.rateLimitedUntil, now() < until {
            return liveUsageCache.rateLimitedUsage(
                for: state,
                retryAfterSeconds: Int(until.timeIntervalSince(now()).rounded(.up)),
                cooldownActive: true,
                now: now()
            )
        }

        // An expired stamp means the call below is doomed. Renew it first when the guards allow;
        // otherwise surface the renewal notice as before.
        if authStore.isExpired(state.oauth) {
            guard allowRenewal, let renewed = await renewToken(for: state) else {
                AppLog.info(LogTag.auth("claude"), "\(state.source.label) token expired; renewal deferred to Claude")
                throw renewalError(for: state)
            }
            var renewedState = state
            renewedState.oauth = renewed
            return try await fetchLiveUsage(state: renewedState, allowRenewal: false)
        }

        let usageURL = try authStore.usageEndpoint()
        let response: HTTPResponse
        do {
            response = try await usageClient.fetchUsage(
                accessToken: state.oauth.accessToken ?? "",
                usageURL: usageURL
            )
        } catch {
            throw ClaudeUsageError.connectionFailed
        }

        if ProviderAuthRetry.isAuthFailure(response) {
            AppLog.warn(LogTag.auth("claude"), "\(state.source.label) unauthorized (\(response.statusCode)); renewal belongs to Claude")
            throw renewalError(for: state)
        }

        // On a 429, start a cooldown (respecting Retry-After) and serve the last-good usage rather
        // than a bare badge.
        if response.statusCode == 429 {
            let retryAfterSeconds = ClaudeUsageMapper.parseRetryAfterSeconds(response, now: now())
            liveUsageCache.startCooldown(until: now().addingTimeInterval(
                TimeInterval(retryAfterSeconds ?? Int(ClaudeLiveUsageCache.rateLimitCooldown))
            ))
            return liveUsageCache.rateLimitedUsage(
                for: state, retryAfterSeconds: retryAfterSeconds, cooldownActive: false, now: now()
            )
        }

        let currentTime = now()
        var mapped = try ClaudeUsageMapper.mapUsageResponse(response, credentials: state.displayOAuth, now: currentTime)
        if let resetGrants = await resolveResetGrantsLine(
            accessToken: state.oauth.accessToken ?? "",
            usageURL: usageURL,
            now: currentTime
        ) {
            mapped.lines.removeAll { $0.label == ClaudeUsageMapper.resetGrantsLabel }
            mapped.lines.append(resetGrants)
        }
        mapped.limitsFetchedAt = currentTime
        mapped.limitsIdentityKey = state.stateFileIdentityKey
        liveUsageCache.recordLiveUsage(mapped)
        return mapped
    }

    /// Fetches Claude's `cedar_ember` reset grants at most once an hour per login. Runs only after
    /// the plain usage call succeeded, so a failure or 429 here only affects the resets row and
    /// never discards the Session/Weekly bars. If the very first read fails transiently (non-429,
    /// no prior answer yet), the check is left unstamped so the next refresh retries immediately;
    /// a 429 always backs off (at least an hour, or `Retry-After` if longer) so rate-limited
    /// accounts never poll `cedar_ember` every 5 minutes.
    private func resolveResetGrantsLine(accessToken: String, usageURL: URL, now: Date) async -> MetricLine? {
        let cached = liveUsageCache.freshResetGrants(at: now)
        if cached.isFresh {
            return cached.line
        }
        let hadPriorAnswer = liveUsageCache.resetGrantsCheck != nil
        do {
            let response = try await usageClient.fetchResetGrants(accessToken: accessToken, usageURL: usageURL)
            if response.statusCode == 429 {
                let retryAfter = ClaudeUsageMapper.parseRetryAfterSeconds(response, now: now)
                let delay = max(ClaudeLiveUsageCache.resetGrantsCheckInterval, TimeInterval(retryAfter ?? 0))
                AppLog.warn(LogTag.plugin("claude"), "reset grants rate-limited (429); backing off for \(Int(delay))s")
                liveUsageCache.recordResetGrants(line: cached.line, at: now, delay: delay)
                return cached.line
            }
            let line = try ClaudeUsageMapper.mapResetGrantsResponse(response, now: now)
            liveUsageCache.recordResetGrants(line: line, at: now)
            return line
        } catch {
            AppLog.warn(LogTag.plugin("claude"), "reset grants read failed: \(error.localizedDescription)")
            if hadPriorAnswer {
                liveUsageCache.recordResetGrants(line: cached.line, at: now)
            }
            return cached.line
        }
    }

    /// The renewal error for a lapsed credential, named after the app that owns it.
    private func renewalError(for state: ClaudeCredentialState) -> ClaudeAuthError {
        state.source == .desktop ? .desktopTokenExpired : .loginRenewalRequired
    }

    /// One guarded renewal attempt for this credential's store, with a per-store cooldown after a
    /// failed attempt so a revoked chain isn't retried every cycle. The renewal's blocking work
    /// (keychain reads, a possible helper subprocess) runs off the main actor.
    private func renewToken(for state: ClaudeCredentialState) async -> ClaudeOAuth? {
        let key: String
        switch state.source {
        case .keychainCurrentUser(let service): key = "keychain:\(service)"
        case .file: key = "file"
        case .keychainLegacy, .desktop, .environment: return nil
        }
        if let until = tokenRenewalCooldownUntil[key], now() < until {
            return nil
        }
        let renewal = tokenRenewal
        let path = authStore.renewalCredentialsPath()
        let outcome = await Task.detached(priority: .utility) {
            await renewal.renew(state: state, credentialsFilePath: path)
        }.value
        switch outcome {
        case .renewed(let oauth), .adopted(let oauth):
            tokenRenewalCooldownUntil[key] = nil
            return oauth
        case .skipped:
            return nil
        case .attemptFailed:
            tokenRenewalCooldownUntil[key] = now().addingTimeInterval(ClaudeTokenRenewal.attemptCooldown)
            return nil
        }
    }
}
