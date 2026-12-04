import Foundation

@MainActor
final class GrokProvider: ProviderRuntime {
    let provider = Provider(
        id: "grok",
        displayName: "Grok",
        icon: .providerMark("grok"),
        links: [
            .init(label: "Usage", url: "https://grok.com/?_s=usage")
        ]
    )

    let authStore: GrokAuthStore
    let usageClient: GrokUsageClient
    let logUsageScanner: GrokLogUsageScanner
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing

    init(
        authStore: GrokAuthStore = GrokAuthStore(),
        usageClient: GrokUsageClient = GrokUsageClient(),
        logUsageScanner: GrokLogUsageScanner = GrokLogUsageScanner(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = ModelPricingStore.livePricing
    ) {
        self.authStore = authStore
        self.usageClient = usageClient
        self.logUsageScanner = logUsageScanner
        self.now = now
        self.pricing = pricing
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "grok.weekly", provider: provider, title: "Weekly", metricLabel: "Weekly limit")
                .exportingLimit("weekly", unit: "percent"),
            .badge(id: "grok.payAsYouGo", provider: provider, title: "Extra Usage", metricLabel: "Pay as you go"),
            .values(
                id: "grok.rateLimitResets",
                provider: provider,
                title: "Rate Limit Resets",
                metricLabel: "Rate Limit Resets",
                traySuffix: "resets",
                showsResetExpiries: true
            )
                .exportingLimit(
                    "rateLimitResets",
                    kind: .balance,
                    unit: "resets",
                    source: .value(kind: .count, label: "available")
                ),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .machineLocal,
                    estimatedCost: true,
                    sourceNote: "From your Grok logs (estimated)"
                )
            // Local spend tiles, estimated from Grok CLI session activity (see GrokLogUsageScanner).
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func hasLocalCredentials() async -> Bool {
        // Same source as `refresh()`: ~/.grok/auth.json with at least one keyed entry.
        await loadOffMainActor { [authStore] in
            ((try? authStore.loadAuthCandidates()) ?? []).isEmpty == false
        }
    }

    func refresh() async -> ProviderSnapshot {
        do {
            return try await loadAndProbe()
        } catch {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    private func loadAndProbe() async throws -> ProviderSnapshot {
        let candidates = try authStore.loadAuthCandidates()
        var sawExpiredCandidate = false
        var lastTransientRefreshError: Error?

        for var state in candidates {
            if authStore.needsRefresh(entry: state.entry, token: state.token) {
                let refreshed: String
                do {
                    refreshed = try await refreshAccessToken(state: &state)
                } catch let authError as GrokAuthError where authError == .expired {
                    if authStore.isExpired(entry: state.entry, token: state.token) {
                        sawExpiredCandidate = true
                        continue
                    }
                    return try await probe(state: &state, accessToken: state.token)
                } catch {
                    if authStore.isExpired(entry: state.entry, token: state.token) {
                        lastTransientRefreshError = error
                        continue
                    }
                    // Proactive renewal failed transiently while the current access token is still
                    // valid: keep using it for this pass and retry renewal on the next refresh.
                    return try await probe(state: &state, accessToken: state.token)
                }
                return try await probe(state: &state, accessToken: refreshed)
            }
            return try await probe(state: &state, accessToken: state.token)
        }

        // Prefer a transient refresh error over `.expired` when any expired candidate failed due to
        // a retryable outage/network error rather than an explicit grant refusal.
        if let lastTransientRefreshError {
            throw lastTransientRefreshError
        }
        if sawExpiredCandidate {
            throw GrokAuthError.expired
        }
        throw GrokAuthError.invalidAuth
    }

    private func probe(state: inout GrokAuthState, accessToken: String) async throws -> ProviderSnapshot {
        // The weekly shared-pool meter and pay-as-you-go badge come from the billing endpoint with
        // `?format=credits` — the call the Grok CLI itself makes. This is the provider's primary
        // remote fetch; a failure here fails the provider like any other usage call, except the
        // team-principal 412, which means the account has no personal quota to show.
        let creditsResponse = try await fetchCreditsConfigWithRetry(accessToken: accessToken, state: &state)
        var mapped: GrokMappedUsage
        var warning: String?
        if GrokUsageMapper.isTeamBillingUnavailable(creditsResponse) {
            // Same shape as Claude without live usage: keep the snapshot successful so the local
            // spend tiles load, and let the dashboard's notice explain the missing quota rows.
            AppLog.warn(
                LogTag.plugin("grok"),
                "credits config unavailable: team principal has no personal team; quota rows omitted, local spend still loads"
            )
            mapped = GrokMappedUsage(lines: [])
            warning = GrokUsageMapper.teamBillingUnavailableWarning
        } else {
            // Token may have rotated during the credits retry; use the live one for the extra RPC.
            let remainingResets = await fetchRemainingResetsBestEffort(accessToken: state.token)
            mapped = try GrokUsageMapper.mapCreditsConfig(
                creditsResponse,
                remainingResets: remainingResets,
                now: now()
            )
        }

        let plan = await fetchPlanName(accessToken: state.token)

        // Local spend tiles, read natively from Grok CLI session activity and priced via the shared
        // pricing store. `scan` is awaited so file discovery + parsing runs off the main actor.
        var usageHistory: ProviderUsageHistory?
        if let scan = await logUsageScanner.scan(daysBack: 30, now: now(), pricing: await pricing()) {
            usageHistory = ProviderUsageHistory(
                series: scan.series,
                modelUsage: scan.modelUsage,
                unknownModelsByDay: scan.unknownModelsByDay
            )
            SpendTileMapper.appendTokenUsage(
                scan.series,
                to: &mapped.lines,
                now: now(),
                unknownModelsByDay: scan.unknownModelsByDay,
                modelUsage: scan.modelUsage,
                modelSourceNote: "From your Grok logs (estimated)"
            )
            SpendTileMapper.appendUsageTrend(scan.series, to: &mapped.lines, now: now(),
                                             note: "From your Grok logs (estimated)")
        }

        return ProviderSnapshot.make(
            provider: provider,
            plan: plan,
            lines: mapped.lines,
            refreshedAt: now(),
            usageHistory: usageHistory,
            warning: warning,
            // An account type, not something a refresh clears.
            warningAction: warning == nil ? nil : .wait
        )
    }

    private func fetchCreditsConfigWithRetry(accessToken: String, state: inout GrokAuthState) async throws -> HTTPResponse {
        var working = state
        defer { state = working }
        return try await ProviderAuthRetry.fetch(
            token: accessToken,
            attempt: { try await self.usageClient.fetchCreditsConfig(accessToken: $0) },
            refreshAccessToken: {
                try await self.refreshAccessToken(state: &working)
            },
            connectionFailed: GrokUsageError.connectionFailed,
            authExpired: GrokAuthError.expired
        )
    }

    /// Renews the OAuth access token via `auth.x.ai`. Only a missing refresh token or an explicit
    /// grant refusal (`invalid_grant`, `refresh_token_*` on 400/401/403) throws `GrokAuthError.expired`;
    /// transport failures, 5xx/429 outages, other non-2xx statuses, and undecodable bodies throw a
    /// `GrokUsageError` so transient failures don't read as an expired login.
    private func refreshAccessToken(state: inout GrokAuthState) async throws -> String {
        guard let refreshToken = authStore.refreshToken(for: state.entry) else {
            throw GrokAuthError.expired
        }

        let response: HTTPResponse
        do {
            response = try await usageClient.refreshToken(
                refreshToken,
                clientID: authStore.clientID(entryKey: state.entryKey, entry: state.entry)
            )
        } catch {
            AppLog.warn(LogTag.auth("grok"), "token refresh request failed (transport): \(error.localizedDescription)")
            throw GrokUsageError.connectionFailed
        }

        if Self.isRefusedRefreshGrant(response) {
            AppLog.warn(LogTag.auth("grok"), "token refresh refused (HTTP \(response.statusCode), grant invalid)")
            throw GrokAuthError.expired
        }
        guard (200..<300).contains(response.statusCode) else {
            AppLog.warn(LogTag.auth("grok"), "token refresh failed (HTTP \(response.statusCode))")
            throw GrokUsageError.requestFailed(response.statusCode)
        }
        guard let decoded = usageClient.decodeRefreshResponse(response),
              !decoded.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            AppLog.warn(LogTag.auth("grok"), "token refresh returned an undecodable or empty access token")
            throw GrokUsageError.invalidResponse
        }

        let accessToken = decoded.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        state.token = accessToken
        state.entry.key = accessToken
        if let refreshToken = decoded.refreshToken?.trimmingCharacters(in: .whitespacesAndNewlines), !refreshToken.isEmpty {
            state.entry.refreshToken = refreshToken
        }
        if let idToken = decoded.idToken?.trimmingCharacters(in: .whitespacesAndNewlines), !idToken.isEmpty {
            state.entry.idToken = idToken
        }

        let expiresAt = refreshExpiryDate(response: decoded, accessToken: accessToken)
        state.entry.expiresAt = RunwayISO8601.string(from: expiresAt)
        // Fail loudly: a swallowed save strands the rotated token on disk (next launch re-refreshes /
        // can surface a false "auth expired"). The refreshed token works for this session, so log and
        // continue rather than fail the live fetch.
        do {
            try authStore.save(state)
        } catch {
            AppLog.error(LogTag.auth("grok"), "failed to persist rotated credentials; using the refreshed token for this session only: \(error.localizedDescription)")
        }
        return accessToken
    }

    private static let refusedGrantCodes: Set<String> = [
        "invalid_grant",
        "refresh_token_expired",
        "refresh_token_reused",
        "refresh_token_invalidated"
    ]

    private static func isRefusedRefreshGrant(_ response: HTTPResponse) -> Bool {
        guard [400, 401, 403].contains(response.statusCode),
              let json = ProviderParse.jsonObject(response.body)
        else { return false }
        let error = json["error"]
        let code = error as? String
            ?? (error as? [String: Any])?["code"] as? String
            ?? json["code"] as? String
        return code.map { refusedGrantCodes.contains($0) } ?? false
    }

    private func refreshExpiryDate(response: GrokRefreshResponse, accessToken: String) -> Date {
        if let expiresIn = response.expiresIn, expiresIn.isFinite, expiresIn > 0 {
            return now().addingTimeInterval(expiresIn)
        }
        if let tokenExpiry = authStore.tokenExpiresAt(accessToken) {
            return tokenExpiry
        }
        return now().addingTimeInterval(60 * 60)
    }

    /// Banked reset tokens (count + expiry). Supplementary to the weekly meter: a network error,
    /// timeout, or unusable payload just yields `nil` and the mapper omits the row. Logged, not
    /// thrown — the user still gets Weekly / Extra Usage even if grok.com's resets RPC is down.
    /// List-only: this never calls `RedeemReset`.
    private func fetchRemainingResetsBestEffort(accessToken: String) async -> HTTPResponse? {
        do {
            return try await usageClient.fetchRemainingResets(accessToken: accessToken)
        } catch {
            AppLog.warn(LogTag.plugin("grok"), "remaining-resets fetch failed; omitting the row: \(error.localizedDescription)")
            return nil
        }
    }

    private func fetchPlanName(accessToken: String) async -> String? {
        do {
            return GrokUsageMapper.planName(from: try await usageClient.fetchSettings(accessToken: accessToken))
        } catch {
            return nil
        }
    }
}
