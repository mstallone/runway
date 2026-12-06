import Foundation

@MainActor
final class ZAIProvider: ProviderRuntime {
    let provider = Provider(
        id: "zai",
        displayName: "Z.ai",
        icon: .providerMark("zai"),
        links: [
            ProviderLink(label: "Dashboard", url: "https://z.ai/manage-apikey/coding-plan/personal/my-plan"),
            ProviderLink(label: "API Keys", url: "https://z.ai/manage-apikey/apikey-list")
        ]
    )

    let authStore: ZAIAuthStore
    let usageClient: ZAIUsageClient
    let now: @Sendable () -> Date

    init(
        authStore: ZAIAuthStore = ZAIAuthStore(),
        usageClient: ZAIUsageClient = ZAIUsageClient(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.authStore = authStore
        self.usageClient = usageClient
        self.now = now
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: "zai.session", provider: provider, title: "Session",
                     metricLabel: "Session")
                .exportingLimit("session", unit: "percent"),
            .percent(id: "zai.weekly", provider: provider, title: "Weekly",
                     metricLabel: "Weekly")
                .exportingLimit("weekly", unit: "percent"),
            .boundedCount(id: "zai.webSearches", provider: provider, title: "Web Searches",
                          metricLabel: "Web Searches", limit: 1000, suffix: "searches",
                          periodDurationMs: ZAIUsageMapper.monthlyPeriodMs)
                .exportingLimit("webSearches", unit: "searches"),
            .values(
                id: "zai.rateLimitResets",
                provider: provider,
                title: "Rate Limit Resets",
                metricLabel: ZAIResetsMapper.lineLabel,
                traySuffix: "resets",
                showsResetExpiries: true
            )
                .exportingLimit(
                    "rateLimitResets",
                    kind: .balance,
                    unit: "resets",
                    source: .value(kind: .count, label: "available")
                )
        ]
    }

    func hasLocalCredentials() async -> Bool {
        // Same source as `refresh()`: a stored or environment-exported API key.
        await loadOffMainActor { [authStore] in authStore.loadAPIKey() } != nil
    }

    func refresh() async -> ProviderSnapshot {
        guard let auth = await loadOffMainActor({ [authStore] in authStore.loadAPIKey() }) else {
            return ProviderSnapshot.error(provider: provider, error: ZAIAuthError.missingKey)
        }

        // The quota endpoint is required; the subscription endpoint is best-effort (plan name only),
        // so a failure there must not blank out the meters. Both are fetched in parallel, and whatever
        // the quota returns is mapped alongside the plan name if the subscription succeeded.
        async let quotaTask = load { try await usageClient.fetchQuota(apiKey: auth.apiKey) }
        async let subscriptionTask = loadOptional { try await usageClient.fetchSubscription(apiKey: auth.apiKey) }
        let (quota, subscription) = await (quotaTask, subscriptionTask)

        switch quota {
        case .success(let body):
            // Z.ai reports a rejected key as HTTP 200 with an embedded `{"code":401,"success":false}`.
            if ZAIUsageMapper.isUnauthorized(body) {
                return ProviderSnapshot.error(provider: provider, error: ZAIAuthError.invalidKey)
            }
            // A valid key whose account has no GLM Coding Plan gets a 2xx with `success:false`. Surface
            // that as a clear provider warning (the header's amber notice) rather than three blank "No
            // data" meters that don't explain why nothing's there.
            if ZAIUsageMapper.isNoCodingPlan(body) {
                return ProviderSnapshot.error(provider: provider, error: ZAIUsageError.noCodingPlan)
            }
            do {
                var mapped = try ZAIUsageMapper.map(quotaBody: body, subscriptionBody: subscription)
                if let resetsLine = await fetchResetsBestEffort(apiKey: auth.apiKey) {
                    mapped.lines.append(resetsLine)
                }
                return ProviderSnapshot.make(provider: provider, plan: mapped.plan, lines: mapped.lines, refreshedAt: now())
            } catch {
                return ProviderSnapshot.error(provider: provider, error: error)
            }
        case .authFailure:
            return ProviderSnapshot.error(provider: provider, error: ZAIAuthError.invalidKey)
        case .failed(let error):
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }

    /// Run the required quota call and classify the outcome: the body on 2xx, an auth failure on
    /// 401/403, or a typed failure for any other non-2xx, transport error, or empty body.
    private func load(_ call: () async throws -> HTTPResponse) async -> QuotaResult {
        do {
            let response = try await call()
            if ProviderAuthRetry.isAuthFailure(response) { return .authFailure }
            guard (200..<300).contains(response.statusCode) else {
                return .failed(.requestFailed(response.statusCode))
            }
            return .success(response.body)
        } catch {
            return .failed(.connectionFailed)
        }
    }

    /// Run the optional subscription call — never throws into the snapshot: a transport error, a
    /// non-2xx, or an auth failure all just mean "no plan name this refresh". Returns just the body
    /// (the only thing the mapper consumes); the outcome is otherwise discarded.
    private func loadOptional(_ call: () async throws -> HTTPResponse) async -> Data? {
        do {
            let response = try await call()
            guard (200..<300).contains(response.statusCode) else { return nil }
            return response.body
        } catch {
            return nil
        }
    }

    /// Best-effort read of banked Session/Weekly resets. A network error, non-2xx, or malformed body
    /// is logged and omits the row rather than failing the quota meters or reporting `0 available`.
    private func fetchResetsBestEffort(apiKey: String) async -> MetricLine? {
        let response: HTTPResponse
        do {
            response = try await usageClient.fetchResets(apiKey: apiKey)
        } catch {
            AppLog.warn(LogTag.plugin("zai"), "reset list fetch failed; omitting row: \(error.localizedDescription)")
            return nil
        }
        guard (200..<300).contains(response.statusCode) else {
            AppLog.warn(LogTag.plugin("zai"), "reset list fetch failed (HTTP \(response.statusCode)); omitting row")
            return nil
        }
        do {
            return try ZAIResetsMapper.line(from: response.body, now: now())
        } catch {
            AppLog.warn(LogTag.plugin("zai"), "reset list unreadable; omitting row: \(error.localizedDescription)")
            return nil
        }
    }
}

extension ZAIProvider: APIKeyManaging {
    var apiKeyStatus: APIKeyStatus { authStore.keyStatus() }
    func currentAPIKey() -> String? { authStore.currentAPIKey() }
    func saveAPIKey(_ key: String) throws { try authStore.saveAPIKey(key) }
    func deleteAPIKey() throws { try authStore.deleteAPIKey() }
}

private enum QuotaResult {
    case success(Data)
    case authFailure
    case failed(ZAIUsageError)
}
