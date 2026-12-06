import Foundation

@MainActor
final class CursorProvider: ProviderRuntime {
    let provider = Provider(
        id: "cursor",
        displayName: "Cursor",
        icon: .providerMark("cursor"),
        links: [
            .init(label: "Status", url: "https://status.cursor.com/"),
            .init(label: "Dashboard", url: "https://www.cursor.com/dashboard")
        ]
    )

    let authStore: CursorAuthStore
    let usageClient: CursorUsageClient
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing

    init(
        authStore: CursorAuthStore = CursorAuthStore(),
        usageClient: CursorUsageClient = CursorUsageClient(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = ModelPricingStore.livePricing
    ) {
        self.authStore = authStore
        self.usageClient = usageClient
        self.now = now
        self.pricing = pricing
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "cursor.usage", provider: provider, title: "Total Usage", metricLabel: "Total usage")
                .exportingLimit("totalUsage", unit: "percent"),
            .percent(id: "cursor.auto", provider: provider, title: "Cursor Models", metricLabel: "Cursor models")
                .exportingLimit("autoUsage", unit: "percent"),
            .percent(id: "cursor.api", provider: provider, title: "Other Models", metricLabel: "Other models")
                .exportingLimit("apiUsage", unit: "percent"),
            .percent(id: "cursor.grokBot", provider: provider, title: "Grok Bot", metricLabel: "Grok Bot usage")
                .exportingLimit("grokBot", unit: "percent"),
            .boundedDollars(id: "cursor.onDemand", provider: provider, title: "Extra Usage", metricLabel: "On-demand", limit: 100, valueWord: "spent")
                .exportingLimit("onDemand", unit: "usd", source: .progressOrValue(kind: .dollars)),
            .boundedCount(id: "cursor.requests", provider: provider, title: "Requests", limit: 500,
                          suffix: "requests", periodDurationMs: CursorUsageMapper.billingPeriodMs)
                .exportingLimit("requests", unit: "requests"),
            .dollarBalance(id: "cursor.credits", provider: provider, title: "Credits", valueWord: "left")
                .exportingLimit("credits", kind: .balance, unit: "usd", source: .value(kind: .dollars)),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .accountWide,
                    estimatedCost: true,
                    sourceNote: "From your Cursor usage export"
                )
        ] + WidgetDescriptor.spendTiles(
            provider: provider,
            valueTooltipNote: WidgetData.cursorUsageHistoryNote
        )
    }

    func hasLocalCredentials() async -> Bool {
        // Same sources as `refresh()`: any auth state (state DB or keychain) counts. A protected
        // keychain item counts too — it is a real login even though only a manual refresh may ask
        // the user to approve reading it.
        await loadOffMainActor { [authStore] in authStore.loadCredentials() } != .none
    }

    func refresh() async -> ProviderSnapshot {
        // A manual refresh may raise the Keychain approval prompt (once, for Runway itself);
        // automatic refreshes stay prompt-free.
        let allowInteraction = ProviderRefreshContext.isManual
        let load = await loadOffMainActor { [authStore] in
            authStore.loadCredentials(allowKeychainInteraction: allowInteraction)
        }
        let state: CursorAuthState
        switch load {
        case .state(let loaded):
            state = loaded
        case .connectRequired:
            // The login exists but hasn't been loaded this process — the neutral Connect
            // affordance, not a warning.
            return ProviderSnapshot.connectPrompt(provider: provider, error: CursorAuthError.keychainConnectRequired)
        case .keychainPermissionRequired:
            return ProviderSnapshot.error(provider: provider, error: CursorAuthError.keychainPermissionRequired)
        case .unreadable:
            // Approval cannot fix a locked keychain or a failing securityd, so don't ask for it.
            return ProviderSnapshot.error(provider: provider, error: CursorAuthError.credentialStoreUnreadable)
        case .stateDatabaseUnreadable:
            return ProviderSnapshot.error(provider: provider, error: CursorAuthError.stateDatabaseUnreadable)
        case .none:
            return ProviderSnapshot.error(provider: provider, error: CursorAuthError.notLoggedIn)
        }

        do {
            return try await probe(authState: state)
        } catch let error as CursorAuthError where error == .loginRenewalRequired {
            // The selected token lapsed or was rejected; try a live copy for the same account from
            // the other local source (app vs `agent` CLI) once before reporting renewal required.
            AppLog.info(
                LogTag.auth("cursor"),
                "\(state.source) token was rejected; looking for this account's other local credential"
            )
            let alternativeLoad = await loadOffMainActor { [authStore] in
                authStore.sameAccountAlternative(to: state, allowKeychainInteraction: allowInteraction)
            }
            let alternative: CursorAuthState
            switch alternativeLoad {
            case .state(let candidate):
                alternative = candidate
            case .connectRequired:
                // The live credential may be the one Runway hasn't loaded yet — offer the connect
                // prompt instead of sending the user to sign in again.
                return ProviderSnapshot.connectPrompt(
                    provider: provider,
                    error: CursorAuthError.keychainConnectRequired
                )
            case .keychainPermissionRequired:
                // The live credential may be the one Runway can't read yet — say so instead of
                // sending the user to sign in again.
                return ProviderSnapshot.error(
                    provider: provider,
                    error: CursorAuthError.keychainPermissionRequired
                )
            case .unreadable:
                return ProviderSnapshot.error(
                    provider: provider,
                    error: CursorAuthError.credentialStoreUnreadable
                )
            case .none, .stateDatabaseUnreadable:
                AppLog.info(
                    LogTag.auth("cursor"),
                    "\(state.source) token rejected and this account has no other local credential; renewal required"
                )
                return ProviderSnapshot.error(provider: provider, error: error)
            }
            AppLog.info(LogTag.auth("cursor"), "retrying with this account's \(alternative.source) credential")
            do {
                return try await probe(authState: alternative)
            } catch let alternativeError as CursorAuthError where alternativeError == .loginRenewalRequired {
                // Both credentials for this account are dead: renewal really is the answer.
                AppLog.info(
                    LogTag.auth("cursor"),
                    "both local Cursor credentials for this account were rejected; renewal required"
                )
                return ProviderSnapshot.error(provider: provider, error: alternativeError)
            } catch {
                // The alternative may be perfectly valid and the problem is connectivity or Cursor
                // itself. Reporting the original renewal notice here would tell the user to sign in
                // again over a network blip, so surface what actually failed.
                AppLog.error(
                    LogTag.auth("cursor"),
                    "this account's other local credential also failed: \(error.localizedDescription)"
                )
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        } catch {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    /// Read-only: Runway never calls Cursor's token endpoint and never writes its state database or
    /// keychain items — the Cursor app owns its login and its rotation. A lapsed token is reported
    /// for renewal, not renewed.
    private func probe(authState: CursorAuthState) async throws -> ProviderSnapshot {
        let accessToken = authState.accessToken?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        guard let accessToken else {
            throw CursorAuthError.notLoggedIn
        }
        // An expired stamp means the calls below are doomed; skip the network round trips. Runway
        // never refreshes a Cursor token — the Cursor app owns rotation — so renewal is Cursor's.
        if authStore.isExpired(accessToken) {
            AppLog.info(LogTag.auth("cursor"), "access token expired; renewal belongs to Cursor")
            throw CursorAuthError.loginRenewalRequired
        }

        let usageResponse: HTTPResponse
        do {
            usageResponse = try await usageClient.fetchUsage(accessToken: accessToken)
        } catch {
            throw CursorUsageError.connectionFailed
        }
        try ProviderAuthRetry.requireSuccess(
            usageResponse,
            authExpired: CursorAuthError.loginRenewalRequired,
            requestFailed: { CursorUsageError.requestFailed($0) }
        )
        guard let usage = ProviderParse.jsonObject(usageResponse.body) else {
            throw CursorUsageError.invalidResponse
        }
        let (planInfoName, planInfoUnavailable, isMerged) = await fetchPlanName(accessToken: accessToken)
        let routingPlanName = CursorUsageMapper.routingPlanName(
            planInfoName: planInfoName,
            membershipType: authState.membershipType
        )
        let displayPlanName = CursorUsageMapper.resolvedPlanName(
            planInfoName: planInfoName,
            membershipType: authState.membershipType
        )
        let fallback = CursorUsageMapper.shouldUseRequestBasedFallback(
            usage: usage,
            planName: routingPlanName,
            planInfoUnavailable: planInfoUnavailable
        )
        if fallback.shouldFallback {
            var mapped = try await usageSummaryAndRequestResult(
                accessToken: accessToken,
                planName: displayPlanName,
                unavailableMessage: fallback.message
            )
            let history = await appendGrokBotAndSpend(to: &mapped.lines, accessToken: accessToken)
            return snapshot(mapped, usageHistory: history)
        }

        if shouldTryGenericRequestFallback(usage: usage, planName: routingPlanName) {
            do {
                var mapped = try await requestBasedResult(
                    accessToken: accessToken,
                    planName: displayPlanName,
                    unavailableMessage: "Cursor request-based usage data unavailable. Try again later."
                )
                let history = await appendGrokBotAndSpend(to: &mapped.lines, accessToken: accessToken)
                return snapshot(mapped, usageHistory: history)
            } catch {
                AppLog.warn(LogTag.plugin("cursor"), "optional request-based usage fallback failed")
            }
        }

        let planInfoFacts = CursorPlanUsageFacts(usage: usage, planName: planInfoName)
        let mapPlanName = (planInfoFacts.hasLimit || planInfoFacts.hasTotalUsagePercent || planInfoFacts.hasTeamModelPools)
            ? planInfoName
            : routingPlanName
        var mapped: CursorMappedUsage
        if isMerged {
            async let creditBalanceBody = fetchOptionalResponse(label: "complat credit balance", request: {
                try await self.usageClient.fetchComplatCreditBalance(accessToken: accessToken)
            })
            async let usageStatusBody = fetchOptionalResponse(label: "usage status", request: {
                try await self.usageClient.fetchUsageStatus(accessToken: accessToken)
            })
            let (rawCreditBalance, rawUsageStatus) = await (creditBalanceBody, usageStatusBody)
            let creditBalance = decodeOptionalJSONObject(label: "complat credit balance", body: rawCreditBalance)
            let usageStatus = decodeOptionalJSONObject(label: "usage status", body: rawUsageStatus)
            mapped = try CursorUsageMapper.mapUsage(
                usage: usage,
                planName: mapPlanName,
                creditGrants: nil,
                stripeBalanceCents: 0,
                unified: CursorUnifiedBilling(creditBalance: creditBalance, usageStatus: usageStatus)
            )
        } else {
            async let creditGrantsBody = fetchOptionalResponse(label: "credit-grants", request: {
                try await self.usageClient.fetchCredits(accessToken: accessToken)
            })
            async let stripeBalanceTask = fetchStripeBalanceCents(accessToken: accessToken)
            let (rawCreditGrants, stripeBalanceCents) = await (creditGrantsBody, stripeBalanceTask)
            let creditGrants = parseCreditGrants(decodeOptionalJSONObject(label: "credit-grants", body: rawCreditGrants))
            mapped = try CursorUsageMapper.mapUsage(
                usage: usage,
                planName: mapPlanName,
                creditGrants: creditGrants,
                stripeBalanceCents: stripeBalanceCents
            )
        }
        mapped.plan = CursorUsageMapper.resolvedPlanLabel(
            planInfoName: planInfoName,
            membershipType: authState.membershipType
        )
        if !isMerged {
            await enrichPrimaryUsageFromSummaryIfNeeded(
                accessToken: accessToken,
                usage: usage,
                planInfoName: planInfoName,
                routingPlanName: routingPlanName,
                membershipType: authState.membershipType,
                mapped: &mapped
            )
        }
        let history = await appendGrokBotAndSpend(to: &mapped.lines, accessToken: accessToken)
        return snapshot(mapped, usageHistory: history)
    }

    /// Model-pool and percent-only Enterprise/Team seats often keep a usable primary usage payload
    /// while omitting on-demand spend there; `usage-summary` still carries Extra Usage and the real
    /// org membership.
    private func enrichPrimaryUsageFromSummaryIfNeeded(
        accessToken: String,
        usage: [String: Any],
        planInfoName: String?,
        routingPlanName: String?,
        membershipType: String?,
        mapped: inout CursorMappedUsage
    ) async {
        let needsOnDemand = !mapped.lines.contains(where: { $0.label == "On-demand" })
        let facts = CursorPlanUsageFacts(usage: usage, planName: planInfoName)
        let isOrg = routingPlanName.map { CursorUsageMapper.orgMembershipTypes.contains($0.lowercased()) } ?? false
        guard isOrg || facts.isTeamByShape else { return }
        if isOrg, !needsOnDemand { return }

        guard let summary = await fetchOptionalJSONObject(label: "usage-summary", request: {
            try await self.usageClient.fetchUsageSummary(accessToken: accessToken)
        }) else {
            return
        }
        guard CursorUsageSummaryMapper.hasUsableSummaryPayload(summary) else {
            AppLog.warn(LogTag.plugin("cursor"), "optional usage-summary response contained no usable usage fields")
            return
        }
        if needsOnDemand {
            CursorUsageSummaryMapper.appendMissingOnDemand(from: summary, to: &mapped.lines, lineTitles: &mapped.lineTitles)
        }
        let summaryMembership = (summary["membershipType"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        mapped.plan = CursorUsageMapper.resolvedPlanLabel(
            planInfoName: planInfoName,
            membershipType: CursorUsageMapper.preferredMembership(local: membershipType, summary: summaryMembership)
        )
    }

    /// Fetches the independent Grok Bot usage and CSV spend export in parallel, then appends them
    /// in deterministic order (Grok Bot before spend tiles).
    private func appendGrokBotAndSpend(to lines: inout [MetricLine], accessToken: String) async -> ProviderUsageHistory? {
        async let grokLineTask = fetchGrokBotUsageLine(accessToken: accessToken)
        async let spendTask = fetchSpendLines(accessToken: accessToken)
        let (grokLine, spend) = await (grokLineTask, spendTask)
        if let grokLine {
            lines.append(grokLine)
        }
        lines.append(contentsOf: spend.lines)
        return spend.history
    }

    /// Grok Bot uses the same Cursor account but keeps a separate weekly allowance. Missing access is
    /// normal for ineligible accounts; malformed data and request failures remain visible in diagnostics.
    private func fetchGrokBotUsageLine(accessToken: String) async -> MetricLine? {
        guard let usage = await fetchOptionalJSONObject(label: "Grok Bot usage", request: {
            try await self.usageClient.fetchGrokBotUsage(accessToken: accessToken)
        }) else {
            return nil
        }
        guard usage["usesPooledEnterpriseAllowance"] as? Bool != true,
              usage["hasNonZeroIncludedLimit"] as? Bool != false,
              usage["includedLimitZero"] as? Bool != true
        else {
            return nil
        }
        guard let line = CursorUsageMapper.mapGrokBotUsage(usage) else {
            if usage["usagePercent"] != nil || usage["hasNonZeroIncludedLimit"] as? Bool == true ||
                usage["hasAvailableUsage"] as? Bool == true {
                AppLog.warn(LogTag.plugin("cursor"), "optional Grok Bot usage response contained invalid usage metadata")
            }
            return nil
        }
        return line
    }

    /// Wall-clock bound on the usage CSV export. The export can stream for minutes on heavy accounts
    /// and the request's own timeout only fires on an idle connection. Up to seven 10s calls can
    /// run ahead of it (six in a probe, plus one when a rejected login restarts the probe), so this
    /// keeps the expected worst case near 130s, inside the 150s `refreshTimeout` that would
    /// otherwise discard the live plan usage along with the spend history.
    static let usageCSVDeadline: TimeInterval = 60

    /// Strictly additive: fetch the usage CSV and build the three per-day spend tiles. Any failure
    /// (no session, deadline, non-2xx, or undecodable body) returns empty lines and nil history, so
    /// the live Cursor mapping is never affected and the spend tiles fall back to "No data".
    private func fetchSpendLines(accessToken: String) async -> (lines: [MetricLine], history: ProviderUsageHistory?) {
        let calendar = Calendar.current
        let end = now()
        let startOfToday = calendar.startOfDay(for: end)
        let start = calendar.date(byAdding: .day, value: -30, to: startOfToday) ?? startOfToday

        let response: HTTPResponse?
        do {
            response = try await usageClient.fetchUsageCSV(
                accessToken: accessToken, start: start, end: end, deadline: Self.usageCSVDeadline
            )
        } catch is DeadlineExceeded {
            AppLog.warn(
                LogTag.plugin("cursor"),
                "usage CSV request exceeded \(Int(Self.usageCSVDeadline))s; skipping spend history this refresh"
            )
            return ([], nil)
        } catch {
            AppLog.warn(LogTag.plugin("cursor"), "usage CSV request failed")
            return ([], nil)
        }
        guard let response else {
            AppLog.warn(LogTag.plugin("cursor"), "usage CSV request could not be prepared from the current session")
            return ([], nil)
        }
        guard (200..<300).contains(response.statusCode) else {
            AppLog.warn(LogTag.plugin("cursor"), "usage CSV request returned HTTP \(response.statusCode)")
            return ([], nil)
        }
        guard let csv = String(data: response.body, encoding: .utf8) else {
            AppLog.warn(LogTag.plugin("cursor"), "usage CSV response was not valid UTF-8")
            return ([], nil)
        }
        let pricing = await pricing()
        do {
            // Off the main actor: a heavy user's 30-day export is thousands of rows of date
            // parsing and pricing lookups, and this refresh path is MainActor-isolated.
            let parsed = try await loadOffMainActor { try CursorUsageCSV.parse(csv: csv, pricing: pricing) }
            if parsed.rejectedRowCount > 0 {
                AppLog.warn(
                    LogTag.plugin("cursor"),
                    "usage CSV ignored \(parsed.rejectedRowCount) malformed row\(parsed.rejectedRowCount == 1 ? "" : "s")"
                )
            }
            var spendLines: [MetricLine] = []
            let history = CursorUsageMapper.appendSpendLines(rows: parsed.rows, now: end, pricing: pricing, to: &spendLines)
            return (spendLines, history)
        } catch let error as CursorUsageCSVError {
            switch error {
            case .missingColumns(let columns):
                AppLog.warn(LogTag.plugin("cursor"), "usage CSV missing required columns: \(columns.joined(separator: ", "))")
            case .malformedCSV:
                AppLog.warn(LogTag.plugin("cursor"), "usage CSV is structurally malformed")
            }
        } catch {
            AppLog.warn(LogTag.plugin("cursor"), "usage CSV could not be parsed")
        }
        return ([], nil)
    }

    private func fetchPlanName(accessToken: String) async -> (String?, Bool, Bool) {
        guard let body = await fetchOptionalJSONObject(label: "plan", request: {
            try await self.usageClient.fetchPlan(accessToken: accessToken)
        }) else {
            return (nil, true, false)
        }
        let isMerged = body["isMerged"] as? Bool == true
        guard let planInfo = body["planInfo"] as? [String: Any],
              let planName = (planInfo["planName"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .nilIfEmpty
        else {
            AppLog.warn(LogTag.plugin("cursor"), "optional plan response contained invalid plan metadata")
            return (nil, true, isMerged)
        }
        return (planName, false, isMerged)
    }

    private func parseCreditGrants(_ body: [String: Any]?) -> [String: Any]? {
        guard let body else { return nil }
        guard let hasCreditGrants = body["hasCreditGrants"] as? Bool else {
            if body["hasCreditGrants"] != nil {
                AppLog.warn(LogTag.plugin("cursor"), "optional credit-grants response contained invalid grant metadata")
            }
            return nil
        }
        if hasCreditGrants {
            guard let totalCents = ProviderParse.number(body["totalCents"]), totalCents > 0,
                  let usedCents = ProviderParse.number(body["usedCents"]), usedCents >= 0 else {
                AppLog.warn(LogTag.plugin("cursor"), "optional credit-grants response contained invalid grant metadata")
                return nil
            }
        }
        return body
    }

    private func fetchStripeBalanceCents(accessToken: String) async -> Double {
        guard let body = await fetchOptionalJSONObject(label: "prepaid-balance", request: {
            try await self.usageClient.fetchStripeBalance(accessToken: accessToken)
        }) else {
            return 0
        }
        guard ProviderParse.number(body["customerBalance"]) != nil else {
            AppLog.warn(LogTag.plugin("cursor"), "optional prepaid-balance response contained invalid balance metadata")
            return 0
        }
        return CursorUsageMapper.stripeBalanceCents(from: body)
    }

    /// Optional endpoints enrich a usable primary snapshot; they never fail the whole provider. Keep
    /// their boundary handling in one place so transport, preparation, status, and schema failures are
    /// all visible with fixed, credential-free diagnostics.
    private func fetchOptionalResponse(
        label: String,
        request: () async throws -> HTTPResponse?
    ) async -> Data? {
        let response: HTTPResponse?
        do {
            response = try await request()
        } catch {
            AppLog.warn(LogTag.plugin("cursor"), "optional \(label) request failed")
            return nil
        }
        guard let response else {
            AppLog.warn(LogTag.plugin("cursor"), "optional \(label) request could not be prepared from the current session")
            return nil
        }
        guard (200..<300).contains(response.statusCode) else {
            AppLog.warn(LogTag.plugin("cursor"), "optional \(label) request returned HTTP \(response.statusCode)")
            return nil
        }
        return response.body
    }

    private func decodeOptionalJSONObject(label: String, body: Data?) -> [String: Any]? {
        guard let body else { return nil }
        guard let object = ProviderParse.jsonObject(body) else {
            AppLog.warn(LogTag.plugin("cursor"), "optional \(label) response was invalid")
            return nil
        }
        return object
    }

    private func fetchOptionalJSONObject(
        label: String,
        request: () async throws -> HTTPResponse?
    ) async -> [String: Any]? {
        let body = await fetchOptionalResponse(label: label, request: request)
        return decodeOptionalJSONObject(label: label, body: body)
    }

    private func requestBasedResult(accessToken: String, planName: String?, unavailableMessage: String) async throws -> CursorMappedUsage {
        do {
            guard let response = try await usageClient.fetchRequestBasedUsage(accessToken: accessToken),
                  (200..<300).contains(response.statusCode),
                  let body = ProviderParse.jsonObject(response.body)
            else {
                throw CursorUsageError.requestBasedUnavailable(unavailableMessage)
            }
            return try CursorUsageMapper.mapRequestBasedUsage(body, planName: planName, unavailableMessage: unavailableMessage)
        } catch let error as CursorUsageError {
            throw error
        } catch {
            throw CursorUsageError.requestBasedUnavailable(unavailableMessage)
        }
    }

    private func usageSummaryAndRequestResult(
        accessToken: String,
        planName: String?,
        unavailableMessage: String
    ) async throws -> CursorMappedUsage {
        let summary = await fetchOptionalJSONObject(label: "usage-summary", request: {
            try await self.usageClient.fetchUsageSummary(accessToken: accessToken)
        })
        if let summary, !CursorUsageSummaryMapper.hasUsableSummaryPayload(summary) {
            AppLog.warn(LogTag.plugin("cursor"), "optional usage-summary response contained no usable usage fields")
        }
        let requestUsage = await fetchOptionalJSONObject(label: "request-based usage", request: {
            try await self.usageClient.fetchRequestBasedUsage(accessToken: accessToken)
        })
        if let requestUsage, !CursorUsageSummaryMapper.hasUsableRequestPayload(requestUsage) {
            AppLog.warn(LogTag.plugin("cursor"), "optional request-based usage response contained no usable usage fields")
        }
        return try CursorUsageSummaryMapper.map(
            summary: summary,
            requestUsage: requestUsage,
            planName: planName,
            unavailableMessage: unavailableMessage
        )
    }

    private func shouldTryGenericRequestFallback(usage: [String: Any], planName: String?) -> Bool {
        CursorPlanUsageFacts(usage: usage, planName: planName).shouldTryGenericRequestFallback
    }

    private func snapshot(_ mapped: CursorMappedUsage, usageHistory: ProviderUsageHistory? = nil) -> ProviderSnapshot {
        ProviderSnapshot.make(
            provider: provider,
            plan: mapped.plan,
            lines: mapped.lines,
            lineTitles: mapped.lineTitles,
            refreshedAt: now(),
            usageHistory: usageHistory
        )
    }
}
