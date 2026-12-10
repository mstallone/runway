import XCTest
@testable import Runway

@MainActor
final class AccountAssemblyCacheTests: XCTestCase {
    private func makeDefaults() -> UserDefaults {
        let suite = "AccountAssemblyCacheTests.\(UUID().uuidString)"
        let defaults = UserDefaults(testSuiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func makeSampleAssembly(home: URL) -> ProviderAccountAssembly {
        ProviderAccountAssembly(
            identityKeysByCard: [
                "claude": "claude-default",
                "claude@11111111": "claude-extra",
                "codex": "codex-default",
            ],
            cardsRejectingAccountStampedCache: ["claude"],
            claudeCards: [
                ClaudeAccountCard(
                    id: "claude@11111111",
                    displayName: "Claude — extra@example.com",
                    configDirPath: home.appendingPathComponent(".claude-extra").path,
                    keychainLiteral: "~/.claude-extra",
                    extraLogRoots: []
                )
            ],
            claudeDefaultDisplayName: "Claude — main@example.com",
            defaultClaudeExtraLogRoots: [],
            codexCards: [
                CodexAccountCard(
                    id: "codex",
                    displayName: "Codex — main@example.com",
                    credentialHomePath: home.appendingPathComponent(".codex").path,
                    logRoots: [home.appendingPathComponent(".codex")],
                    receivesPiUsage: true
                )
            ]
        )
    }

    func testRoundTripsAndFiltersByFamilyWhenStatsAndEnvMatch() throws {
        let defaults = makeDefaults()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("runway-asm-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let cache = AccountAssemblyCache(defaults: defaults, ttl: 300, now: { now }, homeDirectory: { home })
        let env = FakeEnvironment([:])
        let assembly = makeSampleAssembly(home: home)

        cache.store(assembly, environment: env)

        let full = try XCTUnwrap(cache.loadValid(environment: env, familiesFilter: nil))
        XCTAssertEqual(full.identityKeysByCard, assembly.identityKeysByCard)
        XCTAssertEqual(full.claudeCards, assembly.claudeCards)
        XCTAssertEqual(full.codexCards, assembly.codexCards)

        let claudeOnly = try XCTUnwrap(cache.loadValid(environment: env, familiesFilter: ["claude"]))
        XCTAssertEqual(claudeOnly.claudeCards, assembly.claudeCards)
        XCTAssertTrue(claudeOnly.codexCards.isEmpty)
        XCTAssertNil(claudeOnly.identityKeysByCard["codex"])
    }

    func testInvalidatesOnFileChangeEnvChangeAccountsChangeAndTTL() throws {
        let defaults = makeDefaults()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("runway-asm-cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        var clock = Date(timeIntervalSince1970: 1_765_000_000)
        let cache = AccountAssemblyCache(defaults: defaults, ttl: 300, now: { clock }, homeDirectory: { home })
        let env = FakeEnvironment([:])
        let assembly = makeSampleAssembly(home: home)

        // 1. Env change invalidates
        cache.store(assembly, environment: env)
        XCTAssertNil(cache.loadValid(environment: FakeEnvironment(["CODEX_HOME": "/tmp/other"]), familiesFilter: nil))

        // 2. File creation inside watched home (e.g. ~/.claude.json written) invalidates
        let claudeState = home.appendingPathComponent(".claude.json")
        try #"{"oauthAccount":{"accountUuid":"a"}}"#.write(to: claudeState, atomically: true, encoding: .utf8)
        XCTAssertNil(cache.loadValid(environment: env, familiesFilter: nil))

        // 3. Re-store with file present, then accounts store change invalidates
        cache.store(assembly, environment: env)
        XCTAssertNotNil(cache.loadValid(environment: env, familiesFilter: nil))
        defaults.set(Data("changed".utf8), forKey: "runway.providerAccounts.v1")
        XCTAssertNil(cache.loadValid(environment: env, familiesFilter: nil))

        // 4. TTL expiry invalidates
        cache.store(assembly, environment: env)
        clock = clock.addingTimeInterval(301)
        XCTAssertNil(cache.loadValid(environment: env, familiesFilter: nil))
    }

    func testInvalidatesOnFoldedLogRootAndSkipsStoreOnTOCTOUMutation() throws {
        let defaults = makeDefaults()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("runway-asm-folded-\(UUID().uuidString)")
        let foldedDir = home.appendingPathComponent(".codex-folded")
        let cardlessDir = home.appendingPathComponent(".codex-empty")
        try FileManager.default.createDirectory(at: foldedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: cardlessDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let cache = AccountAssemblyCache(defaults: defaults, ttl: 300, now: { now }, homeDirectory: { home })
        let env = FakeEnvironment([:])

        var assembly = makeSampleAssembly(home: home)
        assembly.codexCards[0].logRoots.append(foldedDir)

        // 1. Pre-discovery TOCTOU mutation skips storing the entry.
        let preStamps = cache.capturePreDiscoveryStamps(environment: env)
        try #"{}"#.write(to: cardlessDir.appendingPathComponent("auth.json"), atomically: true, encoding: .utf8)
        cache.store(assembly, environment: env, preDiscoveryStamps: preStamps)
        XCTAssertNil(cache.loadValid(environment: env, familiesFilter: nil))

        // 2. Clean store succeeds, then modifying a folded log root's auth.json invalidates it.
        cache.store(assembly, environment: env)
        XCTAssertNotNil(cache.loadValid(environment: env, familiesFilter: nil))
        try #"{"tokens":{"access_token":"new"}}"#.write(
            to: foldedDir.appendingPathComponent("auth.json"),
            atomically: true,
            encoding: .utf8
        )
        XCTAssertNil(cache.loadValid(environment: env, familiesFilter: nil))
    }

    func testDoesNotPersistAmbientOAuthTokenValueWhileInvalidatingOnPresenceChange() throws {
        let defaults = makeDefaults()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("runway-asm-secret-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let secretToken = "sk-ant-oat01-super-secret-token-value-12345"
        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let cache = AccountAssemblyCache(defaults: defaults, ttl: 300, now: { now }, homeDirectory: { home })
        let assembly = makeSampleAssembly(home: home)

        let withToken = FakeEnvironment(["CLAUDE_CODE_OAUTH_TOKEN": secretToken])
        cache.store(assembly, environment: withToken)

        let storedData = try XCTUnwrap(defaults.data(forKey: AccountAssemblyCache.storageKey))
        let storedText = try XCTUnwrap(String(data: storedData, encoding: .utf8))
        XCTAssertFalse(storedText.contains(secretToken), "OAuth token must never be persisted in UserDefaults")

        // Same presence hits cache; removing the token invalidates it.
        XCTAssertNotNil(cache.loadValid(environment: withToken, familiesFilter: nil))
        XCTAssertNil(cache.loadValid(environment: FakeEnvironment([:]), familiesFilter: nil))
    }

    func testLoadValidRestoresActiveAccountRecordIDsForCustomLabels() throws {
        let defaults = makeDefaults()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("runway-asm-active-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let store = ProviderAccountsStore(defaults: defaults)
        store.reconcile(with: [
            ProviderAccountsStore.AccountObservation(
                family: "claude",
                identityKey: "claude-default",
                label: "main@example.com",
                sources: [
                    ProviderAccountSource(
                        kind: .defaultHome,
                        anchor: home.appendingPathComponent(".claude").path,
                        holdsDefaultSource: true
                    )
                ]
            )
        ])
        XCTAssertNotNil(store.record(backingCardID: "claude"))
        store.rename(cardID: "claude", to: "claude-main")

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let cache = AccountAssemblyCache(defaults: defaults, ttl: 300, now: { now }, homeDirectory: { home })
        let env = FakeEnvironment([:])
        cache.store(
            makeSampleAssembly(home: home),
            environment: env,
            activeAccountRecordIDs: store.activeAccountRecordIDs
        )

        // Fresh store simulates a new CLI process: before loadValid, `record(backingCardID: "claude")` is nil.
        let freshStore = ProviderAccountsStore(defaults: defaults)
        XCTAssertNil(freshStore.record(backingCardID: "claude"))

        let loaded = cache.loadValid(environment: env, familiesFilter: nil, accountsStore: freshStore)
        XCTAssertNotNil(loaded)
        XCTAssertEqual(freshStore.record(backingCardID: "claude")?.customLabel, "claude-main")
    }

    func testInvalidatesWhenSymlinkedCredentialTargetChanges() throws {
        let defaults = makeDefaults()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("runway-asm-symlink-\(UUID().uuidString)")
        let home = root.appendingPathComponent("home")
        let codexDir = home.appendingPathComponent(".codex")
        let externalTarget = root.appendingPathComponent("managed-auth.json")
        try FileManager.default.createDirectory(at: codexDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try #"{"tokens":{"access_token":"acct-a"}}"#.write(to: externalTarget, atomically: true, encoding: .utf8)
        let symlinkPath = codexDir.appendingPathComponent("auth.json")
        try FileManager.default.createSymbolicLink(at: symlinkPath, withDestinationURL: externalTarget)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let cache = AccountAssemblyCache(defaults: defaults, ttl: 300, now: { now }, homeDirectory: { home })
        let env = FakeEnvironment([:])
        let assembly = makeSampleAssembly(home: home)

        cache.store(assembly, environment: env)
        XCTAssertNotNil(cache.loadValid(environment: env, familiesFilter: nil))

        // Updating the symlink's target (without touching the symlink itself) must invalidate the cache.
        try #"{"tokens":{"access_token":"acct-b-longer-token"}}"#.write(
            to: externalTarget,
            atomically: true,
            encoding: .utf8
        )
        XCTAssertNil(cache.loadValid(environment: env, familiesFilter: nil))
    }

    func testInvalidatesWhenRejectedCandidateCredentialFileIsRewrittenInPlace() throws {
        let defaults = makeDefaults()
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("runway-asm-rejected-\(UUID().uuidString)")
        let rejectedCodex = home.appendingPathComponent(".codex-work")
        try FileManager.default.createDirectory(at: rejectedCodex, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }

        let authFile = rejectedCodex.appendingPathComponent("auth.json")
        try #"{}"#.write(to: authFile, atomically: false, encoding: .utf8)

        let now = Date(timeIntervalSince1970: 1_765_000_000)
        let cache = AccountAssemblyCache(defaults: defaults, ttl: 300, now: { now }, homeDirectory: { home })
        let env = FakeEnvironment([:])
        // Assembly omits `.codex-work` because its `auth.json` had no usable OAuth credentials.
        let assembly = makeSampleAssembly(home: home)

        cache.store(assembly, environment: env)
        XCTAssertNotNil(cache.loadValid(environment: env, familiesFilter: nil))

        // Rewriting `auth.json` in place (`atomically: false`) does not change `.codex-work`'s
        // directory mtime, yet must still invalidate the assembly cache.
        try #"{"tokens":{"access_token":"newly-valid-oauth-token"}}"#.write(
            to: authFile,
            atomically: false,
            encoding: .utf8
        )
        XCTAssertNil(cache.loadValid(environment: env, familiesFilter: nil))
    }
}
