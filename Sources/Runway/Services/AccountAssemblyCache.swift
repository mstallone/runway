import Darwin
import Foundation

/// Short-lived, `lstat`-fingerprinted cache for `ProviderAccountAssembly` used by warm CLI reads.
///
/// Validates environment overrides, `ProviderAccountsStore` state, `~` / `~/.config` directory
/// mtimes, every observed identity/credential file, and `~/Library/Keychains/login.keychain-db` via
/// fast POSIX `lstat(2)` (~0.1 ms total) before returning a cached assembly. Any change — account
/// login/logout, added dot-dir, Keychain update, or TTL expiry — falls back to live discovery.
struct AccountAssemblyCache {
    static let storageKey = "runway.accountAssemblyCache.v1"
    static let defaultTTL: TimeInterval = RefreshSetting.interval

    struct FileStatStamp: Codable, Equatable, Sendable {
        var path: String
        var exists: Bool
        var mtimeSec: Int64
        var mtimeNsec: Int64
        var size: Int64
        /// For symlinks, also fingerprint the followed target via `stat(2)` so edits to the target
        /// of a symlinked credential file (e.g. `~/.codex/auth.json`) invalidate the cache even
        /// when the symlink's own `lstat` metadata is unchanged.
        var targetExists: Bool?
        var targetMtimeSec: Int64?
        var targetMtimeNsec: Int64?
        var targetSize: Int64?
        var targetIno: UInt64?

        static func capture(path: String) -> FileStatStamp {
            var lst = stat()
            guard lstat(path, &lst) == 0 else {
                return FileStatStamp(path: path, exists: false, mtimeSec: 0, mtimeNsec: 0, size: 0)
            }
            if (lst.st_mode & S_IFMT) == S_IFLNK {
                var target = stat()
                if stat(path, &target) == 0 {
                    return FileStatStamp(
                        path: path,
                        exists: true,
                        mtimeSec: Int64(lst.st_mtimespec.tv_sec),
                        mtimeNsec: Int64(lst.st_mtimespec.tv_nsec),
                        size: Int64(lst.st_size),
                        targetExists: true,
                        targetMtimeSec: Int64(target.st_mtimespec.tv_sec),
                        targetMtimeNsec: Int64(target.st_mtimespec.tv_nsec),
                        targetSize: Int64(target.st_size),
                        targetIno: UInt64(target.st_ino)
                    )
                }
                return FileStatStamp(
                    path: path,
                    exists: true,
                    mtimeSec: Int64(lst.st_mtimespec.tv_sec),
                    mtimeNsec: Int64(lst.st_mtimespec.tv_nsec),
                    size: Int64(lst.st_size),
                    targetExists: false
                )
            }
            return FileStatStamp(
                path: path,
                exists: true,
                mtimeSec: Int64(lst.st_mtimespec.tv_sec),
                mtimeNsec: Int64(lst.st_mtimespec.tv_nsec),
                size: Int64(lst.st_size)
            )
        }
    }

    struct CachedClaudeCard: Codable, Equatable, Sendable {
        var id: String
        var displayName: String
        var configDirPath: String
        var keychainLiteral: String
        var extraLogRootPaths: [String]
    }

    struct CachedCodexCard: Codable, Equatable, Sendable {
        var id: String
        var displayName: String
        var credentialHomePath: String
        var logRootPaths: [String]
        var receivesPiUsage: Bool
    }

    struct Entry: Codable, Equatable, Sendable {
        var cachedAt: Date
        var envFingerprint: [String: String]
        /// Presence-only flag for `CLAUDE_CODE_OAUTH_TOKEN` — never persist the token value itself.
        var hasAmbientClaudeToken: Bool
        var accountsHash: UInt64
        var watchedStats: [FileStatStamp]
        var identityKeysByCard: [String: String]
        var cardsRejectingAccountStampedCache: [String]
        var claudeCards: [CachedClaudeCard]
        var claudeDefaultDisplayName: String?
        var defaultClaudeExtraLogRootPaths: [String]
        var codexCards: [CachedCodexCard]
        var activeAccountRecordIDs: [String]
    }

    /// Non-secret path and endpoint variables that affect account discovery. Secret variables such
    /// as `CLAUDE_CODE_OAUTH_TOKEN` must never appear here.
    private static let envKeys = [
        "CLAUDE_CONFIG_DIR",
        "CODEX_HOME",
        "XDG_CONFIG_HOME",
        "USER_TYPE",
        "USE_LOCAL_OAUTH",
        "USE_STAGING_OAUTH",
        "CLAUDE_LOCAL_OAUTH_API_BASE",
        "CLAUDE_CODE_CUSTOM_OAUTH_URL",
    ]

    private let defaults: UserDefaults
    private let ttl: TimeInterval
    private let now: () -> Date
    private let homeDirectory: () -> URL

    init(
        defaults: UserDefaults,
        ttl: TimeInterval = AccountAssemblyCache.defaultTTL,
        now: @escaping () -> Date = Date.init,
        homeDirectory: @escaping () -> URL = { FileManager.default.homeDirectoryForCurrentUser }
    ) {
        self.defaults = defaults
        self.ttl = ttl
        self.now = now
        self.homeDirectory = homeDirectory
    }

    @MainActor
    func loadValid(
        environment: EnvironmentReading,
        familiesFilter: Set<String>?,
        accountsStore: ProviderAccountsStore? = nil
    ) -> ProviderAccountAssembly? {
        guard let data = defaults.data(forKey: Self.storageKey),
              let entry = try? JSONDecoder().decode(Entry.self, from: data)
        else { return nil }

        let age = now().timeIntervalSince(entry.cachedAt)
        guard age >= 0, age < ttl else { return nil }
        guard entry.envFingerprint == Self.captureEnvironment(environment) else { return nil }
        guard entry.hasAmbientClaudeToken == Self.hasAmbientClaudeToken(environment) else { return nil }
        guard entry.accountsHash == Self.accountsStateHash(defaults: defaults) else { return nil }

        for stamp in entry.watchedStats {
            guard FileStatStamp.capture(path: stamp.path) == stamp else { return nil }
        }

        let targetFamilies = familiesFilter.map { ProviderAccountID.families.intersection($0) }
            ?? ProviderAccountID.families
        let includeClaude = targetFamilies.contains("claude")
        let includeCodex = targetFamilies.contains("codex")

        // Restore launch-active record IDs into the caller's store so custom labels and
        // multi-account sibling disambiguation match live discovery.
        if let accountsStore {
            let filteredActive = entry.activeAccountRecordIDs.filter {
                targetFamilies.contains(ProviderAccountID.family(of: $0))
            }
            accountsStore.restoreActiveRecordIDs(Set(filteredActive))
        }

        let filteredIdentities = entry.identityKeysByCard.filter { cardID, _ in
            targetFamilies.contains(ProviderAccountID.family(of: cardID))
        }
        let filteredRejected = Set(entry.cardsRejectingAccountStampedCache.filter {
            targetFamilies.contains(ProviderAccountID.family(of: $0))
        })

        return ProviderAccountAssembly(
            identityKeysByCard: filteredIdentities,
            cardsRejectingAccountStampedCache: filteredRejected,
            claudeCards: includeClaude ? entry.claudeCards.map {
                ClaudeAccountCard(
                    id: $0.id,
                    displayName: $0.displayName,
                    configDirPath: $0.configDirPath,
                    keychainLiteral: $0.keychainLiteral,
                    extraLogRoots: $0.extraLogRootPaths.map { URL(fileURLWithPath: $0) }
                )
            } : [],
            claudeDefaultDisplayName: includeClaude ? entry.claudeDefaultDisplayName : nil,
            defaultClaudeExtraLogRoots: includeClaude
                ? entry.defaultClaudeExtraLogRootPaths.map { URL(fileURLWithPath: $0) }
                : [],
            codexCards: includeCodex ? entry.codexCards.map {
                CodexAccountCard(
                    id: $0.id,
                    displayName: $0.displayName,
                    credentialHomePath: $0.credentialHomePath,
                    logRoots: $0.logRootPaths.map { URL(fileURLWithPath: $0) },
                    receivesPiUsage: $0.receivesPiUsage
                )
            } : [],
            codexIdentityCache: includeCodex ? CodexHomeIdentityCache(defaults: defaults) : nil
        )
    }

    /// Captures stamps for baseline watched paths prior to live discovery so `store` can detect
    /// concurrent file/directory mutations during the discovery window (TOCTOU guard).
    func capturePreDiscoveryStamps(environment: EnvironmentReading) -> [FileStatStamp] {
        collectBaselinePaths(environment: environment).map(FileStatStamp.capture)
    }

    @MainActor
    func store(
        _ assembly: ProviderAccountAssembly,
        environment: EnvironmentReading,
        activeAccountRecordIDs: Set<String> = [],
        preDiscoveryStamps: [FileStatStamp]? = nil
    ) {
        if let preDiscoveryStamps {
            for stamp in preDiscoveryStamps {
                guard FileStatStamp.capture(path: stamp.path) == stamp else { return }
            }
        }
        let watchedPaths = collectWatchedPaths(assembly: assembly, environment: environment)
        let entry = Entry(
            cachedAt: now(),
            envFingerprint: Self.captureEnvironment(environment),
            hasAmbientClaudeToken: Self.hasAmbientClaudeToken(environment),
            accountsHash: Self.accountsStateHash(defaults: defaults),
            watchedStats: watchedPaths.map(FileStatStamp.capture),
            identityKeysByCard: assembly.identityKeysByCard,
            cardsRejectingAccountStampedCache: Array(assembly.cardsRejectingAccountStampedCache).sorted(),
            claudeCards: assembly.claudeCards.map {
                CachedClaudeCard(
                    id: $0.id,
                    displayName: $0.displayName,
                    configDirPath: $0.configDirPath,
                    keychainLiteral: $0.keychainLiteral,
                    extraLogRootPaths: $0.extraLogRoots.map(\.path)
                )
            },
            claudeDefaultDisplayName: assembly.claudeDefaultDisplayName,
            defaultClaudeExtraLogRootPaths: assembly.defaultClaudeExtraLogRoots.map(\.path),
            codexCards: assembly.codexCards.map {
                CachedCodexCard(
                    id: $0.id,
                    displayName: $0.displayName,
                    credentialHomePath: $0.credentialHomePath,
                    logRootPaths: $0.logRoots.map(\.path),
                    receivesPiUsage: $0.receivesPiUsage
                )
            },
            activeAccountRecordIDs: activeAccountRecordIDs.sorted()
        )
        if let data = try? JSONEncoder().encode(entry) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    private func collectBaselinePaths(environment: EnvironmentReading) -> [String] {
        let homeURL = homeDirectory()
        let home = homeURL.path
        var paths: [String] = [
            home,
            "\(home)/.config",
            "\(home)/Library/Keychains/login.keychain-db",
            "\(home)/.claude.json",
            "\(home)/.claude/.credentials.json",
            "\(home)/.codex/auth.json",
            "\(home)/.config/codex/auth.json",
        ]

        // Watch every candidate dot-dir in `~` and subdir in `~/.config`, plus their identity and
        // credential files (even if currently absent or rejected) so both file creation and
        // in-place rewrites immediately invalidate the cache.
        var candidateDirs = FastDirectoryScan.subdirectories(of: homeURL)
            .filter { $0.lastPathComponent.hasPrefix(".") }
        candidateDirs += FastDirectoryScan.subdirectories(of: homeURL.appendingPathComponent(".config"))
        for dir in candidateDirs {
            paths.append(dir.path)
            paths.append("\(dir.path)/.claude.json")
            paths.append("\(dir.path)/.credentials.json")
            paths.append("\(dir.path)/auth.json")
        }
        if let rawXDG = environment.value(for: "XDG_CONFIG_HOME")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawXDG.isEmpty {
            let xdg = expandTilde(rawXDG, home: home)
            paths.append("\(xdg)/claude")
            paths.append("\(xdg)/claude/.claude.json")
            paths.append("\(xdg)/claude/.credentials.json")
        }

        if let rawClaude = environment.value(for: "CLAUDE_CONFIG_DIR")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawClaude.isEmpty {
            for part in rawClaude.split(separator: ",") {
                let expanded = expandTilde(part.trimmingCharacters(in: .whitespaces), home: home)
                paths.append(expanded)
                paths.append("\(expanded)/.claude.json")
                paths.append("\(expanded)/.credentials.json")
            }
        }
        if let rawCodex = environment.value(for: "CODEX_HOME")?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawCodex.isEmpty {
            for part in rawCodex.split(separator: ",") {
                let expanded = expandTilde(part.trimmingCharacters(in: .whitespaces), home: home)
                paths.append(expanded)
                paths.append("\(expanded)/auth.json")
            }
        }
        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    private func collectWatchedPaths(
        assembly: ProviderAccountAssembly,
        environment: EnvironmentReading
    ) -> [String] {
        var paths = collectBaselinePaths(environment: environment)

        for root in assembly.defaultClaudeExtraLogRoots {
            paths.append(root.path)
            paths.append("\(root.path)/.claude.json")
            paths.append("\(root.path)/.credentials.json")
        }
        for card in assembly.claudeCards {
            paths.append(card.configDirPath)
            paths.append("\(card.configDirPath)/.claude.json")
            paths.append("\(card.configDirPath)/.credentials.json")
            for root in card.extraLogRoots {
                paths.append(root.path)
                paths.append("\(root.path)/.claude.json")
                paths.append("\(root.path)/.credentials.json")
            }
        }
        for card in assembly.codexCards {
            paths.append(card.credentialHomePath)
            paths.append("\(card.credentialHomePath)/auth.json")
            for root in card.logRoots {
                paths.append(root.path)
                paths.append("\(root.path)/auth.json")
            }
        }

        var seen = Set<String>()
        return paths.filter { seen.insert($0).inserted }
    }

    private func expandTilde(_ path: String, home: String) -> String {
        guard path == "~" || path.hasPrefix("~/") else { return path }
        return home + String(path.dropFirst(1))
    }

    private static func captureEnvironment(_ environment: EnvironmentReading) -> [String: String] {
        var result: [String: String] = [:]
        for key in envKeys {
            if let value = environment.value(for: key) {
                result[key] = value
            }
        }
        return result
    }

    private static func hasAmbientClaudeToken(_ environment: EnvironmentReading) -> Bool {
        environment.value(for: "CLAUDE_CODE_OAUTH_TOKEN")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty != nil
    }

    /// Fast 64-bit FNV-1a hash of the persisted accounts store blob so renames or account edits invalidate immediately.
    private static func accountsStateHash(defaults: UserDefaults) -> UInt64 {
        guard let data = defaults.data(forKey: "runway.providerAccounts.v1") else { return 0 }
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }
}
