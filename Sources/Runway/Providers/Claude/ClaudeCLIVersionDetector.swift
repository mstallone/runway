import Foundation

/// Resolves the locally installed Claude Code CLI version for `ClaudeUsageClient`'s `User-Agent`
/// (`claude-cli/<version> (external, cli)`).
///
/// Resolution order:
/// 1. Zero-subprocess fast path when the resolved `claude` binary sits inside a versioned native
///    (`.../claude/versions/<ver>`) or Homebrew Cask (`.../Caskroom/claude-code/<ver>/claude`) path.
/// 2. Cached `<claude> --version` output keyed by the executable's `(realPath, mtime, size, inode)`
///    fingerprint (30-minute TTL) so repeated refreshes and multiple Claude cards never re-spawn the CLI.
/// 3. Built-in `fallbackVersion` floor when `claude` is absent (e.g. Claude Desktop-only installs),
///    unreadable, or older than the known-good floor.
actor ClaudeCLIVersionDetector {
    /// Minimum version sent in `User-Agent`. Updated periodically; newer installed CLIs win automatically.
    static let fallbackVersion = "2.1.337"
    static let executableName = "claude"
    static let commandTimeout: TimeInterval = 3
    static let cacheTTL: TimeInterval = 30 * 60
    static let failureCacheTTL: TimeInterval = 5 * 60
    static let defaultFallbackDirectories = [
        "~/.local/bin",
        "/opt/homebrew/bin",
        "/usr/local/bin"
    ]

    static let shared = ClaudeCLIVersionDetector()

    private struct ExecutableFingerprint: Equatable {
        let realPath: String
        let modificationDate: Date
        let fileSize: UInt64
        let inode: UInt64
    }

    private struct CacheEntry {
        let fingerprint: ExecutableFingerprint?
        let version: String
        let cachedAt: Date
        let ttl: TimeInterval
    }

    private let processRunner: any ProcessRunning
    private let processPath: @Sendable () -> String?
    private let loginShellPath: @Sendable () -> String?
    private let fallbackDirectories: [String]
    private let isExecutableFile: @Sendable (String) -> Bool
    private let resolveSymlinks: @Sendable (String) -> String
    private let now: @Sendable () -> Date

    private var cache: CacheEntry?
    private var inFlight: Task<(version: String, detected: Bool), Never>?

    init(
        processRunner: any ProcessRunning = SystemProcessRunner(),
        processPath: @escaping @Sendable () -> String? = { ProcessInfo.processInfo.environment["PATH"] },
        loginShellPath: @escaping @Sendable () -> String? = { LoginShellEnvironment.shared.value(for: "PATH") },
        fallbackDirectories: [String] = ClaudeCLIVersionDetector.defaultFallbackDirectories,
        isExecutableFile: @escaping @Sendable (String) -> Bool = ClaudeCLIVersionDetector.defaultIsExecutableFile,
        resolveSymlinks: @escaping @Sendable (String) -> String = ClaudeCLIVersionDetector.defaultResolveSymlinks,
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.processRunner = processRunner
        self.processPath = processPath
        self.loginShellPath = loginShellPath
        self.fallbackDirectories = fallbackDirectories
        self.isExecutableFile = isExecutableFile
        self.resolveSymlinks = resolveSymlinks
        self.now = now
    }

    /// Returns the effective Claude Code version string (always valid semver and >= `fallbackVersion`).
    func resolveVersion() async -> String {
        if let inFlight {
            return await inFlight.value.version
        }

        let currentTime = now()
        if let cache, cache.fingerprint == nil,
           currentTime.timeIntervalSince(cache.cachedAt) < cache.ttl {
            return cache.version
        }

        guard let resolved = resolveExecutable() else {
            cache = CacheEntry(
                fingerprint: nil,
                version: Self.fallbackVersion,
                cachedAt: currentTime,
                ttl: Self.failureCacheTTL
            )
            return Self.fallbackVersion
        }
        let executable = resolved.path

        let resolvedPath = resolveSymlinks(executable)
        if let pathVersion = Self.versionFromInstallPath(resolvedPath) {
            return Self.effectiveVersion(detected: pathVersion)
        }

        let fingerprint = Self.fingerprint(atPath: resolvedPath)
        if let cache,
           let fingerprint,
           cache.fingerprint == fingerprint,
           currentTime.timeIntervalSince(cache.cachedAt) < cache.ttl {
            return cache.version
        }

        let runner = processRunner
        let env = subprocessEnvironment(executable: executable, includeLoginShellPath: resolved.usedLoginShellPath)
        let task = Task<(version: String, detected: Bool), Never> {
            let detected = await Self.runVersionCommand(
                executable: executable,
                environment: env,
                runner: runner
            )
            return (Self.effectiveVersion(detected: detected), detected != nil)
        }
        inFlight = task
        let result = await task.value
        inFlight = nil
        cache = CacheEntry(
            fingerprint: fingerprint,
            version: result.version,
            cachedAt: now(),
            ttl: result.detected ? Self.cacheTTL : Self.failureCacheTTL
        )
        return result.version
    }

    // MARK: - Path & output parsing

    /// Extracts a semver string from known versioned Claude Code install layouts without spawning a process:
    /// - Native installer: `.../claude/versions/<version>`
    /// - Homebrew Cask:    `.../Caskroom/claude-code/<version>/claude`
    static func versionFromInstallPath(_ resolvedPath: String) -> String? {
        let url = URL(fileURLWithPath: resolvedPath).standardizedFileURL
        let last = url.lastPathComponent
        let parent = url.deletingLastPathComponent()
        let grandParent = parent.deletingLastPathComponent()

        if parent.lastPathComponent == "versions",
           grandParent.lastPathComponent == "claude",
           let parsed = parseVersionToken(last) {
            return parsed
        }
        if last == executableName,
           (grandParent.lastPathComponent == "claude-code" || grandParent.lastPathComponent.hasPrefix("claude-code@")),
           grandParent.deletingLastPathComponent().lastPathComponent == "Caskroom",
           let parsed = parseVersionToken(parent.lastPathComponent) {
            return parsed
        }
        return nil
    }

    /// Parses the first token of `claude --version` output (e.g. `"2.1.337 (Claude Code)\n"` -> `"2.1.337"`).
    static func parseVersionOutput(_ output: String) -> String? {
        guard let firstLine = output
            .split(whereSeparator: \.isNewline)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) })
            .first(where: { !$0.isEmpty }),
              let firstToken = firstLine.split(whereSeparator: \.isWhitespace).first
        else { return nil }
        return parseVersionToken(String(firstToken))
    }

    /// Validates a strict ASCII semver token so malformed output can never inject HTTP header characters.
    static func parseVersionToken(_ token: String) -> String? {
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.wholeMatch(of: /[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?/) != nil else {
            return nil
        }
        return trimmed
    }

    /// Returns `detected` when it is at least `fallbackVersion`, otherwise `fallbackVersion`.
    static func effectiveVersion(detected: String?, floor: String = fallbackVersion) -> String {
        guard let detected, let detectedKey = semverKey(detected), let floorKey = semverKey(floor) else {
            return floor
        }
        return detectedKey >= floorKey ? detected : floor
    }

    private struct SemverKey: Comparable {
        let major: Int
        let minor: Int
        let patch: Int
        let isStable: Bool

        static func < (lhs: SemverKey, rhs: SemverKey) -> Bool {
            if lhs.major != rhs.major { return lhs.major < rhs.major }
            if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
            if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
            return !lhs.isStable && rhs.isStable
        }
    }

    private static func semverKey(_ version: String) -> SemverKey? {
        let parts = version.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let numbers = parts[0].split(separator: ".").compactMap { Int($0) }
        guard numbers.count == 3 else { return nil }
        return SemverKey(
            major: numbers[0],
            minor: numbers[1],
            patch: numbers[2],
            isStable: parts.count == 1
        )
    }

    // MARK: - Executable lookup & subprocess

    private func resolveExecutable() -> (path: String, usedLoginShellPath: Bool)? {
        let searchOrder: [(usedLoginShellPath: Bool, directories: () -> [String])] = [
            (false, { Self.splitPath(self.processPath()) }),
            (true, { Self.splitPath(self.loginShellPath()) }),
            (false, { self.fallbackDirectories })
        ]
        for (usedLoginShellPath, directories) in searchOrder {
            for directory in Self.absoluteDirectories(directories()) {
                let candidate = (directory as NSString).appendingPathComponent(Self.executableName)
                if isExecutableFile(candidate) {
                    return (candidate, usedLoginShellPath)
                }
            }
        }
        return nil
    }

    private func subprocessEnvironment(executable: String, includeLoginShellPath: Bool) -> [String: String] {
        var directories = [(executable as NSString).deletingLastPathComponent]
            + Self.splitPath(processPath())
        if includeLoginShellPath {
            directories += Self.splitPath(loginShellPath())
        }
        directories += fallbackDirectories
        let path = Self.absoluteDirectories(directories).joined(separator: ":")
        return ["NO_COLOR": "1", "PATH": path]
    }

    private static func runVersionCommand(
        executable: String,
        environment: [String: String],
        runner: any ProcessRunning
    ) async -> String? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let version: String?
                do {
                    let result = try runner.run(
                        executable: executable,
                        arguments: ["--version"],
                        environment: environment,
                        timeout: commandTimeout
                    )
                    if result.succeeded, let parsed = parseVersionOutput(result.stdout) {
                        version = parsed
                    } else {
                        AppLog.warn(
                            LogTag.plugin("claude"),
                            "claude --version returned exit \(result.exitCode); using fallback version \(fallbackVersion)"
                        )
                        version = nil
                    }
                } catch {
                    AppLog.warn(
                        LogTag.plugin("claude"),
                        "claude --version failed (\(error.localizedDescription)); using fallback version \(fallbackVersion)"
                    )
                    version = nil
                }
                continuation.resume(returning: version)
            }
        }
    }

    private static func fingerprint(atPath path: String) -> ExecutableFingerprint? {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let modificationDate = attributes[.modificationDate] as? Date,
              let fileSize = (attributes[.size] as? NSNumber)?.uint64Value,
              let inode = (attributes[.systemFileNumber] as? NSNumber)?.uint64Value
        else { return nil }
        return ExecutableFingerprint(
            realPath: path,
            modificationDate: modificationDate,
            fileSize: fileSize,
            inode: inode
        )
    }

    private static func splitPath(_ value: String?) -> [String] {
        guard let value, !value.isEmpty else { return [] }
        return value.split(separator: ":").map(String.init)
    }

    private static func absoluteDirectories(_ directories: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in directories {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let expanded = expandHome(trimmed)
            guard expanded.hasPrefix("/"), seen.insert(expanded).inserted else { continue }
            result.append(expanded)
        }
        return result
    }

    private static func defaultIsExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else { return false }
        return FileManager.default.isExecutableFile(atPath: path)
    }

    private static func defaultResolveSymlinks(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    }
}
