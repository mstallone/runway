import Foundation

/// Tracks pool quota for Antigravity via the `agy` CLI (`agy usage --json`, falling back to
/// `agy -p "/usage"` on older versions), plus local token/spend activity scanned incrementally from
/// Antigravity's local conversation transcripts.
///
/// Quotas are shown as up to four percent meters: the shared Gemini pool (`Session`, `Weekly`) and
/// the shared non-Gemini pool (`Claude`, `Claude Weekly`), each with a rolling 5-hour and weekly
/// window. Usage Trend and the Today / Yesterday / Last 30 Days tiles are estimated from local
/// transcript logs and feed the dashboard's Total Spend card.
@MainActor
final class AntigravityProvider: ProviderRuntime {
    static let localSourceNote = "From your Antigravity logs (estimated)"

    let provider = Provider(id: "antigravity", displayName: "Antigravity", icon: .providerMark("antigravity"))

    let usageClient: AntigravityUsageClient
    let logUsageScanner: AntigravityLogUsageScanner
    let now: @Sendable () -> Date
    let pricing: @Sendable () async -> ModelPricing

    init(
        usageClient: AntigravityUsageClient = AntigravityUsageClient(),
        logUsageScanner: AntigravityLogUsageScanner = AntigravityLogUsageScanner(),
        now: @escaping @Sendable () -> Date = Date.init,
        pricing: @escaping @Sendable () async -> ModelPricing = ModelPricingStore.livePricing
    ) {
        self.usageClient = usageClient
        self.logUsageScanner = logUsageScanner
        self.now = now
        self.pricing = pricing
    }

    var widgetDescriptors: [WidgetDescriptor] {
        [
            .percent(id: AntigravityMetric.geminiID, provider: provider, title: AntigravityMetric.sessionLabel, sessionStartSignal: .missingResetDate)
                .exportingLimit("geminiSession", unit: "percent"),
            .percent(id: AntigravityMetric.geminiWeeklyID, provider: provider, title: AntigravityMetric.weeklyLabel)
                .exportingLimit("geminiWeekly", unit: "percent"),
            .percent(id: AntigravityMetric.claudeID, provider: provider, title: AntigravityMetric.claudeLabel, sessionStartSignal: .missingResetDate)
                .exportingLimit("nonGeminiSession", unit: "percent"),
            .percent(id: AntigravityMetric.claudeWeeklyID, provider: provider, title: AntigravityMetric.claudeWeeklyLabel)
                .exportingLimit("nonGeminiWeekly", unit: "percent"),
            .usageTrend(provider: provider)
                .exportingHistory(
                    scope: .machineLocal,
                    estimatedCost: true,
                    sourceNote: Self.localSourceNote
                ),
        ] + WidgetDescriptor.spendTiles(provider: provider)
    }

    func hasLocalCredentials() async -> Bool {
        await loadOffMainActor { [usageClient] in
            usageClient.resolveExecutable() != nil
        }
    }

    func refresh() async -> ProviderSnapshot {
        let refreshedAt = now()
        do {
            try Task.checkCancellation()
            // Run the local incremental transcript scan concurrently with `agy` usage lookup so
            // local activity adds no wait time to the refresh.
            async let usageOutputTask: AntigravityCLIOutput = loadOffMainActor { [usageClient] in
                try Task.checkCancellation()
                return try usageClient.fetchUsage()
            }
            async let localScanTask: LogUsageScan? = logUsageScanner.scan(
                daysBack: 30,
                now: refreshedAt,
                pricing: await pricing()
            )

            let output = try await usageOutputTask
            guard var lines = AntigravityUsageMapper.parseUsageOutput(output.stdout) else {
                let combined = output.combined
                let preview = LogRedaction.bodyPreview(combined)
                if let authError = AntigravityUsageClient.classifyAuthError(in: combined) {
                    AppLog.warn(
                        LogTag.plugin("antigravity"),
                        "agy usage exited 0 with auth error\(preview.isEmpty ? "" : ": \(preview)")"
                    )
                    throw authError
                }
                AppLog.warn(
                    LogTag.plugin("antigravity"),
                    "agy usage returned no recognizable quota rows\(preview.isEmpty ? "" : ": \(preview)")"
                )
                throw AntigravityError.invalidOutput
            }

            var usageHistory: ProviderUsageHistory?
            if let scan = await localScanTask {
                usageHistory = ProviderUsageHistory(
                    series: scan.series,
                    modelUsage: scan.modelUsage,
                    unknownModelsByDay: scan.unknownModelsByDay
                )
                SpendTileMapper.appendTokenUsage(
                    scan.series,
                    to: &lines,
                    now: refreshedAt,
                    unknownModelsByDay: scan.unknownModelsByDay,
                    modelUsage: scan.modelUsage,
                    modelSourceNote: Self.localSourceNote
                )
                SpendTileMapper.appendUsageTrend(
                    scan.series,
                    to: &lines,
                    now: refreshedAt,
                    note: Self.localSourceNote
                )
            }

            return ProviderSnapshot.make(
                provider: provider,
                plan: nil,
                lines: lines,
                refreshedAt: now(),
                usageHistory: usageHistory
            )
        } catch {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }
}
