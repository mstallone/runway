import XCTest
@testable import Runway

final class SettingsMigratorTests: XCTestCase {
    // MARK: - Fresh vs. legacy vs. existing

    /// A genuine first launch (empty domain) records the current schema and runs no migrations — the
    /// stores seed their own current-shape defaults afterward.
    func testFreshInstallStampsCurrentAndRunsNothing() {
        let (defaults, domain) = makeDefaults("Fresh")

        let result = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain, current: 3, migrations: recording(1, 2, 3)
        )

        XCTAssertEqual(result, 3)
        XCTAssertEqual(defaults.integer(forKey: SettingsMigrator.schemaVersionKey), 3)
        XCTAssertNil(ranVersions(defaults), "a fresh install must not run historical migrations")
    }

    /// An interruption after migration but before `FirstRunSeeder` must not turn the next launch into an
    /// existing install. The durable marker resumes first-run work and is cleared only after the seed.
    func testInterruptedFreshInstallKeepsFirstRunSeedPendingUntilCompleted() {
        let (defaults, domain) = makeDefaults("InterruptedFresh")

        XCTAssertTrue(SettingsMigrator.prepareFirstRunSeed(defaults: defaults, domainName: domain))
        let result = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain, current: 3, migrations: recording(1, 2, 3)
        )

        XCTAssertEqual(result, 3)
        XCTAssertNil(ranVersions(defaults), "the pending marker must not make a fresh install look legacy")
        XCTAssertTrue(
            SettingsMigrator.prepareFirstRunSeed(defaults: defaults, domainName: domain),
            "the next launch must resume first-run seeding"
        )

        SettingsMigrator.completeFirstRunSeed(defaults: defaults)

        XCTAssertFalse(
            SettingsMigrator.prepareFirstRunSeed(defaults: defaults, domainName: domain),
            "a completed seed must not run on later launches"
        )
    }

    /// An install that predates the schema-version key (settings present, no version) is migrated forward
    /// from v0 — every step runs, in order, and existing settings are kept.
    func testLegacyInstallMigratesFromZeroAndKeepsSettings() {
        let (defaults, domain) = makeDefaults("Legacy")
        defaults.set("custom", forKey: "runway.layout.v1")  // pre-existing settings, no schema version

        let result = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain, current: 3, migrations: recording(1, 2, 3)
        )

        XCTAssertEqual(result, 3)
        XCTAssertEqual(ranVersions(defaults), [1, 2, 3])
        XCTAssertEqual(defaults.string(forKey: "runway.layout.v1"), "custom", "existing settings preserved")
    }

    // MARK: - Cascading

    /// The headline case: a big version jump runs every intermediate step in ascending order and stops
    /// at current — a v7 install opening a v13 build.
    func testCascadeRunsAllIntermediateStepsInOrder() {
        let (defaults, domain) = makeDefaults("Cascade")
        defaults.set(7, forKey: SettingsMigrator.schemaVersionKey)

        let result = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain,
            current: 13, migrations: recording(1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13)
        )

        XCTAssertEqual(result, 13)
        XCTAssertEqual(ranVersions(defaults), [8, 9, 10, 11, 12, 13], "only steps above the stored version, in order")
    }

    /// Migrations declared out of order are still applied by ascending version.
    func testStepsApplyInAscendingOrderRegardlessOfDeclaration() {
        let (defaults, domain) = makeDefaults("Order")
        defaults.set(0, forKey: SettingsMigrator.schemaVersionKey)

        SettingsMigrator.migrate(
            defaults: defaults, domainName: domain,
            current: 3, migrations: [recordingStep(3), recordingStep(1), recordingStep(2)]
        )

        XCTAssertEqual(ranVersions(defaults), [1, 2, 3])
    }

    /// Already at the current version: nothing runs.
    func testSameVersionIsNoOp() {
        let (defaults, domain) = makeDefaults("Same")
        defaults.set(3, forKey: SettingsMigrator.schemaVersionKey)

        let result = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain, current: 3, migrations: recording(1, 2, 3)
        )

        XCTAssertEqual(result, 3)
        XCTAssertNil(ranVersions(defaults))
    }

    /// A build older than the stored version (downgrade) leaves the recorded version untouched and runs
    /// nothing — old migrations are never replayed backward.
    func testDowngradeLeavesVersionUntouched() {
        let (defaults, domain) = makeDefaults("Downgrade")
        defaults.set(5, forKey: SettingsMigrator.schemaVersionKey)

        let result = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain, current: 3, migrations: recording(1, 2, 3)
        )

        XCTAssertEqual(result, 5)
        XCTAssertEqual(defaults.integer(forKey: SettingsMigrator.schemaVersionKey), 5)
        XCTAssertNil(ranVersions(defaults))
    }

    /// A version bump with no data change for the top step still records reaching `current`, so the
    /// cascade isn't re-evaluated every launch.
    func testReachesCurrentEvenWhenTopVersionsHaveNoStep() {
        let (defaults, domain) = makeDefaults("Gap")
        defaults.set(0, forKey: SettingsMigrator.schemaVersionKey)

        let result = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain, current: 5, migrations: recording(1, 2)
        )

        XCTAssertEqual(result, 5)
        XCTAssertEqual(defaults.integer(forKey: SettingsMigrator.schemaVersionKey), 5)
        XCTAssertEqual(ranVersions(defaults), [1, 2])
    }

    // MARK: - Resilience

    /// The version is persisted after EACH step, and a failing step stops the cascade at the last
    /// success so the next launch resumes instead of replaying completed steps.
    func testFailureStopsCascadeAndResumesNextLaunch() {
        let (defaults, domain) = makeDefaults("Failure")
        defaults.set(0, forKey: SettingsMigrator.schemaVersionKey)

        let result = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain,
            current: 3, migrations: [recordingStep(1), failingStep(2), recordingStep(3)]
        )

        XCTAssertEqual(result, 1, "stops at the last successful step")
        XCTAssertEqual(defaults.integer(forKey: SettingsMigrator.schemaVersionKey), 1)
        XCTAssertEqual(ranVersions(defaults), [1], "the step after the failure does not run")

        // Next launch, failure resolved: resumes from v1 and finishes without replaying v1.
        let resumed = SettingsMigrator.migrate(
            defaults: defaults, domainName: domain, current: 3, migrations: recording(1, 2, 3)
        )
        XCTAssertEqual(resumed, 3)
        XCTAssertEqual(ranVersions(defaults), [1, 2, 3], "resumes at v2; v1 not replayed")
    }

    // MARK: - Regression (the old domain-wipe bug)

    /// The old reset wiped the whole defaults domain on an app update. The migrator must never discard
    /// unrelated settings — an up-to-date install keeps every key untouched.
    func testMigrateNeverWipesExistingSettings() {
        let (defaults, domain) = makeDefaults("NoWipe")
        defaults.set(true, forKey: "thirdPartyPreference")
        defaults.set("custom", forKey: "runway.layout.v1")
        defaults.set(720.0, forKey: "runway.panelHeight")
        defaults.set(SettingsSchema.current, forKey: SettingsMigrator.schemaVersionKey)

        SettingsMigrator.migrate(defaults: defaults, domainName: domain)  // real (shipped) schema

        XCTAssertTrue(defaults.bool(forKey: "thirdPartyPreference"))
        XCTAssertEqual(defaults.string(forKey: "runway.layout.v1"), "custom")
        XCTAssertEqual(defaults.double(forKey: "runway.panelHeight"), 720.0)
    }

    /// A legacy install (no schema version) running the real, shipped schema keeps its settings while
    /// being stamped forward through every migration.
    func testLegacyInstallKeepsSettingsUnderShippedSchema() {
        let (defaults, domain) = makeDefaults("LegacyReal")
        defaults.set(true, forKey: "thirdPartyPreference")

        let result = SettingsMigrator.migrate(defaults: defaults, domainName: domain)

        XCTAssertEqual(result, SettingsSchema.current)
        XCTAssertTrue(defaults.bool(forKey: "thirdPartyPreference"))
    }

    // MARK: - v2: enabled-list unification + known-provider set

    /// A legacy disabled-list install converts to the equivalent enabled list: everything on except the
    /// explicitly disabled IDs — behavior-preserving — and the known set records the providers of the
    /// v2 era so none of them is later treated as "new" and probed.
    @MainActor  // `ProviderEnablementStore` (used to verify the migrated shape) is main-actor.
    func testV2ConvertsLegacyDisabledListToEnabledList() {
        let (defaults, domain) = makeDefaults("V2Legacy")
        defaults.set(1, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set(["devin", "grok"], forKey: "runway.disabledProviders.v1")

        let result = SettingsMigrator.migrate(defaults: defaults, domainName: domain)

        XCTAssertEqual(result, SettingsSchema.current)
        let enabled = Set(defaults.stringArray(forKey: "runway.enabledProviders.v1") ?? [])
        XCTAssertEqual(enabled, Set(SettingsSchema.v2ProviderIDs).subtracting(["devin", "grok"]))
        XCTAssertNil(defaults.stringArray(forKey: "runway.disabledProviders.v1"), "legacy key removed")
        XCTAssertEqual(
            Set(defaults.stringArray(forKey: "runway.knownProviders.v1") ?? []),
            Set(SettingsSchema.v2ProviderIDs)
        )

        // The store loads the migrated shape: same effective on/off set, now in enabled-list mode.
        let store = ProviderEnablementStore(defaults: defaults)
        XCTAssertNotNil(store.enabledIDs)
        XCTAssertTrue(store.isEnabled("claude"))
        XCTAssertFalse(store.isEnabled("devin"))
        XCTAssertFalse(store.isEnabled("grok"))
    }

    func testV3RemovesRetiredBetaUpdatePreferenceWithoutTouchingOtherSettings() {
        let (defaults, domain) = makeDefaults("V3RetiredBetaPreference")
        defaults.set(2, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set(true, forKey: "betaUpdatesEnabled")
        defaults.set("custom", forKey: "runway.layout.v1")

        let result = SettingsMigrator.migrate(
            defaults: defaults,
            domainName: domain,
            current: 3,
            migrations: SettingsSchema.migrations
        )

        XCTAssertEqual(result, 3)
        XCTAssertNil(defaults.object(forKey: "betaUpdatesEnabled"))
        XCTAssertEqual(defaults.string(forKey: "runway.layout.v1"), "custom")
    }

    func testV4RemovesRetiredTelemetryDomainWithoutTouchingSettings() {
        let (defaults, domain) = makeDefaults("V4RetiredTelemetry")
        let telemetryDomain = "\(domain).telemetry"
        let telemetryDefaults = UserDefaults(testSuiteName: telemetryDomain)!
        defaults.set(3, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set("custom", forKey: "openusage.layout.v1")
        telemetryDefaults.set("install-uuid", forKey: "installID")
        telemetryDefaults.set("2026-07-27", forKey: "activeDay")
        telemetryDefaults.set(Data([0x01, 0x02]), forKey: "providerDays")

        let result = SettingsMigrator.migrate(defaults: defaults, domainName: domain)

        XCTAssertEqual(result, SettingsSchema.current)
        // No key may survive. macOS 27 reports a removed domain as empty rather than absent.
        XCTAssertTrue((defaults.persistentDomain(forName: telemetryDomain) ?? [:]).isEmpty)
        XCTAssertEqual(defaults.string(forKey: "openusage.layout.v1"), "custom")

        // The cleanup is safe to retry after an interrupted launch that left data behind.
        telemetryDefaults.set("install-uuid", forKey: "installID")
        defaults.set(3, forKey: SettingsMigrator.schemaVersionKey)
        XCTAssertEqual(SettingsMigrator.migrate(defaults: defaults, domainName: domain), SettingsSchema.current)
        XCTAssertTrue((defaults.persistentDomain(forName: telemetryDomain) ?? [:]).isEmpty)
    }

    func testV5MovesGrokBotAboveExtraUsageAndGrokResetsAboveUsageStats() throws {
        let (defaults, domain) = makeDefaults("V5MetricOrder")
        defaults.set(4, forKey: SettingsMigrator.schemaVersionKey)
        let key = "runway.layout.v1.metricOrderByProvider"
        let saved: [String: [String]] = [
            "cursor": [
                "cursor.usage", "cursor.auto", "cursor.api", "cursor.onDemand",
                "cursor.trend", "cursor.today", "cursor.yesterday", "cursor.last30",
                "cursor.grokBot"
            ],
            "grok": [
                "grok.weekly", "grok.payAsYouGo", "grok.trend",
                "grok.today", "grok.yesterday", "grok.last30",
                "grok.rateLimitResets"
            ],
            "codex": [
                "codex.weekly", "codex.rateLimitResets", "codex.trend",
                "codex.today", "codex.yesterday", "codex.last30"
            ]
        ]
        defaults.set(try JSONEncoder().encode(saved), forKey: key)

        XCTAssertEqual(SettingsMigrator.migrate(defaults: defaults, domainName: domain), SettingsSchema.current)

        let migrated = try JSONDecoder().decode(
            [String: [String]].self,
            from: try XCTUnwrap(defaults.data(forKey: key))
        )
        XCTAssertEqual(migrated["cursor"], [
            "cursor.usage", "cursor.auto", "cursor.api", "cursor.grokBot", "cursor.onDemand",
            "cursor.trend", "cursor.today", "cursor.yesterday", "cursor.last30"
        ])
        XCTAssertEqual(migrated["grok"], [
            "grok.weekly", "grok.payAsYouGo", "grok.rateLimitResets", "grok.trend",
            "grok.today", "grok.yesterday", "grok.last30"
        ])
        XCTAssertEqual(migrated["codex"], saved["codex"], "unrelated providers stay untouched")
    }

    func testV6PromotesMuseWeeklyAndStarsBothMeters() {
        let (defaults, domain) = makeDefaults("V6MuseLayout")
        defaults.set(5, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set(
            ["muse.weekly", "claude.trend", "cursor.onDemand"],
            forKey: "runway.layout.v1.expandedMetrics"
        )
        defaults.set(
            ["muse.weekly", "cursor.requests"],
            forKey: "runway.layout.v1.expandOnEnable"
        )
        defaults.set(
            ["claude.session", "cursor.auto"],
            forKey: "runway.layout.v1.menuBarPins"
        )

        XCTAssertEqual(SettingsMigrator.migrate(defaults: defaults, domainName: domain, current: 6), 6)

        XCTAssertEqual(
            defaults.stringArray(forKey: "runway.layout.v1.expandedMetrics"),
            ["claude.trend", "cursor.onDemand"]
        )
        XCTAssertEqual(
            defaults.stringArray(forKey: "runway.layout.v1.expandOnEnable"),
            ["cursor.requests"]
        )
        XCTAssertEqual(
            defaults.stringArray(forKey: "runway.layout.v1.menuBarPins"),
            ["claude.session", "cursor.auto", "muse.session", "muse.weekly"]
        )
    }

    /// A legacy install with no disabled providers (the all-on default) converts to all-on.
    func testV2ConvertsAllOnLegacyInstall() {
        let (defaults, domain) = makeDefaults("V2AllOn")
        defaults.set(1, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set("custom", forKey: "runway.layout.v1")  // some settings, so not a fresh install

        SettingsMigrator.migrate(defaults: defaults, domainName: domain)

        XCTAssertEqual(
            Set(defaults.stringArray(forKey: "runway.enabledProviders.v1") ?? []),
            Set(SettingsSchema.v2ProviderIDs)
        )
    }

    /// An install already in enabled-list mode (fresh-installed after first-run detection shipped)
    /// keeps its enabled set untouched and only gains the known set.
    func testV2LeavesExistingEnabledListAloneAndSeedsKnownSet() {
        let (defaults, domain) = makeDefaults("V2EnabledList")
        defaults.set(1, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set(["claude", "cursor"], forKey: "runway.enabledProviders.v1")

        SettingsMigrator.migrate(defaults: defaults, domainName: domain)

        XCTAssertEqual(
            Set(defaults.stringArray(forKey: "runway.enabledProviders.v1") ?? []),
            ["claude", "cursor"]
        )
        XCTAssertEqual(
            Set(defaults.stringArray(forKey: "runway.knownProviders.v1") ?? []),
            Set(SettingsSchema.v2ProviderIDs)
        )
    }

    /// Re-running the v2 step (an interrupted upgrade replays it) changes nothing.
    func testV2IsIdempotent() {
        let (defaults, domain) = makeDefaults("V2Idempotent")
        defaults.set(1, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set(["codex"], forKey: "runway.disabledProviders.v1")

        SettingsMigrator.migrate(defaults: defaults, domainName: domain)
        let enabledAfterFirst = defaults.stringArray(forKey: "runway.enabledProviders.v1")
        defaults.set(1, forKey: SettingsMigrator.schemaVersionKey)  // simulate an interrupted upgrade
        SettingsMigrator.migrate(defaults: defaults, domainName: domain)

        XCTAssertEqual(defaults.stringArray(forKey: "runway.enabledProviders.v1"), enabledAfterFirst)
    }

    func testV7MigratesOpenRouterCreditsPinToBalanceWithoutDuplicating() {
        let (defaults, domain) = makeDefaults("V7CreditsPin")
        defaults.set(6, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set(["claude.session", "openrouter.credits", "zai.session"], forKey: "runway.layout.v1.menuBarPins")

        SettingsMigrator.migrate(defaults: defaults, domainName: domain)

        XCTAssertEqual(
            defaults.stringArray(forKey: "runway.layout.v1.menuBarPins"),
            ["claude.session", "openrouter.balance", "zai.session"]
        )
        // Replaying v7 (an interrupted upgrade) is idempotent.
        defaults.set(6, forKey: SettingsMigrator.schemaVersionKey)
        SettingsMigrator.migrate(defaults: defaults, domainName: domain)
        XCTAssertEqual(
            defaults.stringArray(forKey: "runway.layout.v1.menuBarPins"),
            ["claude.session", "openrouter.balance", "zai.session"]
        )

        let (dupDefaults, dupDomain) = makeDefaults("V7CreditsPinDedup")
        dupDefaults.set(6, forKey: SettingsMigrator.schemaVersionKey)
        dupDefaults.set(["openrouter.credits", "openrouter.balance"], forKey: "runway.layout.v1.menuBarPins")

        SettingsMigrator.migrate(defaults: dupDefaults, domainName: dupDomain)

        XCTAssertEqual(
            dupDefaults.stringArray(forKey: "runway.layout.v1.menuBarPins"),
            ["openrouter.balance"]
        )

        let (absentDefaults, absentDomain) = makeDefaults("V7CreditsPinAbsent")
        absentDefaults.set(6, forKey: SettingsMigrator.schemaVersionKey)
        SettingsMigrator.migrate(defaults: absentDefaults, domainName: absentDomain)
        XCTAssertNil(absentDefaults.stringArray(forKey: "runway.layout.v1.menuBarPins"))

        let (unchangedDefaults, unchangedDomain) = makeDefaults("V7CreditsPinUnchanged")
        unchangedDefaults.set(6, forKey: SettingsMigrator.schemaVersionKey)
        unchangedDefaults.set(["claude.session", "zai.session"], forKey: "runway.layout.v1.menuBarPins")
        SettingsMigrator.migrate(defaults: unchangedDefaults, domainName: unchangedDomain)
        XCTAssertEqual(
            unchangedDefaults.stringArray(forKey: "runway.layout.v1.menuBarPins"),
            ["claude.session", "zai.session"]
        )
    }

    func testV8MovesCursorAndOpenCodeTrendsToExpandedWithoutDuplicating() {
        let (defaults, domain) = makeDefaults("V8TrendsOnDemand")
        defaults.set(7, forKey: SettingsMigrator.schemaVersionKey)
        defaults.set(["claude.trend", "cursor.today"], forKey: "runway.layout.v1.expandedMetrics")

        SettingsMigrator.migrate(defaults: defaults, domainName: domain)

        XCTAssertEqual(
            defaults.stringArray(forKey: "runway.layout.v1.expandedMetrics"),
            ["claude.trend", "cursor.today", "cursor.trend", "opencode.trend"]
        )
        // Replaying v8 is idempotent.
        defaults.set(7, forKey: SettingsMigrator.schemaVersionKey)
        SettingsMigrator.migrate(defaults: defaults, domainName: domain)
        XCTAssertEqual(
            defaults.stringArray(forKey: "runway.layout.v1.expandedMetrics"),
            ["claude.trend", "cursor.today", "cursor.trend", "opencode.trend"]
        )

        // Legacy install with no expandedMetrics key is untouched.
        let (absentDefaults, absentDomain) = makeDefaults("V8TrendsAbsent")
        absentDefaults.set(7, forKey: SettingsMigrator.schemaVersionKey)
        SettingsMigrator.migrate(defaults: absentDefaults, domainName: absentDomain)
        XCTAssertNil(absentDefaults.stringArray(forKey: "runway.layout.v1.expandedMetrics"))
    }

    // MARK: - Schema integrity

    /// Guards against editing the migration list without bumping `current` (or vice versa): every
    /// migration targets a unique version in `1...current`, and `current` is at least the highest one.
    func testShippedSchemaIsConsistent() {
        let versions = SettingsSchema.migrations.map(\.version)
        XCTAssertEqual(Set(versions).count, versions.count, "migration versions must be unique")
        XCTAssertGreaterThanOrEqual(
            SettingsSchema.current, versions.max() ?? SettingsSchema.current,
            "bump SettingsSchema.current when you add a migration"
        )
        for version in versions {
            XCTAssertGreaterThanOrEqual(version, 1, "schema versions start at 1")
            XCTAssertLessThanOrEqual(version, SettingsSchema.current)
        }
    }

    // MARK: - Helpers

    private static let ranKey = "test.ran"

    private func makeDefaults(_ name: String) -> (UserDefaults, String) {
        let suite = "RunwayTests.SettingsMigrator.\(name).\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (defaults, suite)
    }

    /// A migration that appends its version to a list in `defaults`, so a test can assert exactly which
    /// steps ran and in what order.
    private func recordingStep(_ version: Int) -> SettingsMigration {
        SettingsMigration(version: version) { defaults in
            var ran = defaults.array(forKey: Self.ranKey) as? [Int] ?? []
            ran.append(version)
            defaults.set(ran, forKey: Self.ranKey)
        }
    }

    private func recording(_ versions: Int...) -> [SettingsMigration] {
        versions.map(recordingStep)
    }

    /// A migration that always throws, to exercise the stop-and-resume path.
    private func failingStep(_ version: Int) -> SettingsMigration {
        SettingsMigration(version: version) { _ in throw MigrationTestError.boom }
    }

    /// The recorded run order, or `nil` if no step ran.
    private func ranVersions(_ defaults: UserDefaults) -> [Int]? {
        defaults.array(forKey: Self.ranKey) as? [Int]
    }

    private enum MigrationTestError: Error { case boom }
}
