import Foundation

/// Tracks pool quota for Antigravity by running `agy -p "/usage"`.
///
/// Quotas are shown as up to four percent meters: the shared Gemini pool (`Session`, `Weekly`) and
/// the shared non-Gemini pool (`Claude`, `Claude Weekly`), each with a rolling 5-hour and weekly
/// window.
@MainActor
final class AntigravityProvider: ProviderRuntime {
    let provider = Provider(id: "antigravity", displayName: "Antigravity", icon: .providerMark("antigravity"))

    let usageClient: AntigravityUsageClient
    let now: @Sendable () -> Date

    init(
        usageClient: AntigravityUsageClient = AntigravityUsageClient(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.usageClient = usageClient
        self.now = now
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
                .exportingLimit("nonGeminiWeekly", unit: "percent")
        ]
    }

    func hasLocalCredentials() async -> Bool {
        await loadOffMainActor { [usageClient] in
            usageClient.resolveExecutable() != nil
        }
    }

    func refresh() async -> ProviderSnapshot {
        do {
            try Task.checkCancellation()
            let output = try await loadOffMainActor { [usageClient] in
                try Task.checkCancellation()
                return try usageClient.fetchUsage()
            }
            guard let lines = AntigravityUsageMapper.parseUsageOutput(output.stdout) else {
                let combined = output.combined
                let preview = LogRedaction.bodyPreview(combined)
                if let authError = AntigravityUsageClient.classifyAuthError(in: combined) {
                    AppLog.warn(
                        LogTag.plugin("antigravity"),
                        "agy -p \"/usage\" exited 0 with auth error\(preview.isEmpty ? "" : ": \(preview)")"
                    )
                    throw authError
                }
                AppLog.warn(
                    LogTag.plugin("antigravity"),
                    "agy -p \"/usage\" returned no recognizable quota rows\(preview.isEmpty ? "" : ": \(preview)")"
                )
                throw AntigravityError.invalidOutput
            }
            return ProviderSnapshot.make(provider: provider, plan: nil, lines: lines, refreshedAt: now())
        } catch {
            return ProviderSnapshot.error(provider: provider, error: error)
        }
    }
}
