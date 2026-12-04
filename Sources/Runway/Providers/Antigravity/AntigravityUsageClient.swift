import Foundation

/// Output captured from a successful `agy -p "/usage"` invocation.
struct AntigravityCLIOutput: Sendable, Equatable {
    var stdout: String
    var stderr: String

    var combined: String {
        [stderr, stdout]
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
}

/// Locates the `agy` CLI and runs `agy -p "/usage"` to read Antigravity quota usage.
struct AntigravityUsageClient: Sendable {
    static let executableName = "agy"
    static let usageArguments = ["-p", "/usage"]
    static let commandTimeout: TimeInterval = 20
    static let defaultFallbackDirectories = [
        "~/.local/bin",
        "/opt/homebrew/bin",
        "/usr/local/bin"
    ]

    var processRunner: ProcessRunning
    var processPath: @Sendable () -> String?
    var loginShellPath: @Sendable () -> String?
    var fallbackDirectories: [String]
    var isExecutableFile: @Sendable (String) -> Bool

    init(
        processRunner: ProcessRunning = SystemProcessRunner(),
        processPath: @escaping @Sendable () -> String? = { ProcessInfo.processInfo.environment["PATH"] },
        loginShellPath: @escaping @Sendable () -> String? = { LoginShellEnvironment.shared.value(for: "PATH") },
        fallbackDirectories: [String] = Self.defaultFallbackDirectories,
        isExecutableFile: @escaping @Sendable (String) -> Bool = Self.defaultIsExecutableFile
    ) {
        self.processRunner = processRunner
        self.processPath = processPath
        self.loginShellPath = loginShellPath
        self.fallbackDirectories = fallbackDirectories
        self.isExecutableFile = isExecutableFile
    }

    /// Resolve `agy` without touching the network: process `PATH` first, then the captured login
    /// shell `PATH` (for GUI launches where launchd strips user paths), then standard install dirs.
    /// Relative `PATH` entries (such as `.`) are skipped to avoid CWD hijacking. Potentially
    /// invokes the one-time login-shell capture, so call off the main actor.
    func resolveExecutable() -> String? {
        // Each source is read only when the previous one has no `agy`, so a hit on the process
        // `PATH` never pays for the login-shell capture.
        let searchOrder: [() -> [String]] = [
            { Self.splitPath(processPath()) },
            { Self.splitPath(loginShellPath()) },
            { fallbackDirectories }
        ]
        for directories in searchOrder {
            for directory in Self.absoluteDirectories(directories()) {
                let candidate = (directory as NSString).appendingPathComponent(Self.executableName)
                if isExecutableFile(candidate) {
                    return candidate
                }
            }
        }
        return nil
    }

    /// Execute `agy -p "/usage"` and return its stdout/stderr. Blocking subprocess I/O — call off
    /// the main actor.
    func fetchUsage() throws -> AntigravityCLIOutput {
        guard let executable = resolveExecutable() else {
            AppLog.info(LogTag.plugin("antigravity"), "agy CLI not found on PATH or in standard locations")
            throw AntigravityError.cliNotFound
        }

        let result: ProcessResult
        do {
            result = try processRunner.run(
                executable: executable,
                arguments: Self.usageArguments,
                environment: subprocessEnvironment(executable: executable),
                timeout: Self.commandTimeout
            )
        } catch {
            AppLog.warn(LogTag.plugin("antigravity"), "agy -p \"/usage\" failed to run: \(error.localizedDescription)")
            throw AntigravityError.unavailable
        }

        let output = AntigravityCLIOutput(stdout: result.stdout, stderr: result.stderr)
        guard result.succeeded else {
            let combined = output.combined
            let preview = LogRedaction.bodyPreview(combined)
            AppLog.warn(
                LogTag.plugin("antigravity"),
                "agy -p \"/usage\" exited \(result.exitCode)\(preview.isEmpty ? "" : ": \(preview)")"
            )
            if let authError = Self.classifyAuthError(in: combined) {
                throw authError
            }
            throw AntigravityError.unavailable
        }

        return output
    }

    /// Inspect CLI error text for login/expiry signals so the UI can distinguish "sign in again"
    /// from a transient outage. Strips ANSI formatting first and matches auth-specific phrases so
    /// unrelated text (such as "See log in /tmp/agy.log") never marks a valid login disconnected.
    static func classifyAuthError(in text: String) -> AntigravityError? {
        let lower = AntigravityUsageMapper.stripANSI(text).lowercased()
        let expiredSignals = [
            "token expired",
            "session expired",
            "credentials expired",
            "invalid_grant",
            "reauthenticate",
            "re-authenticate",
            "re-login"
        ]
        if expiredSignals.contains(where: { lower.contains($0) }) {
            return .authExpired
        }
        let notSignedInSignals = [
            "not logged in",
            "not signed in",
            "not authenticated",
            "logged out",
            "signed out",
            "login required",
            "please sign in",
            "please log in",
            "must sign in",
            "must log in",
            "need to sign in",
            "need to log in",
            "run agy to sign in",
            "run agy to log in",
            "run `agy` to sign in",
            "run `agy` to log in",
            "unauthenticated",
            "unauthorized",
            "no credentials",
            "missing credentials",
            "authentication required"
        ]
        if notSignedInSignals.contains(where: { lower.contains($0) }) {
            return .notSignedIn
        }
        return nil
    }

    /// `agy` runs with color off and a `PATH` that starts with its own directory, followed by every
    /// directory searched for it, so anything it launches resolves the same way from a GUI launch.
    private func subprocessEnvironment(executable: String) -> [String: String] {
        let directories = [(executable as NSString).deletingLastPathComponent]
            + Self.splitPath(processPath())
            + Self.splitPath(loginShellPath())
            + fallbackDirectories
        var seen = Set<String>()
        let path = Self.absoluteDirectories(directories)
            .filter { seen.insert($0).inserted }
            .joined(separator: ":")
        return ["NO_COLOR": "1", "PATH": path]
    }

    private static func splitPath(_ path: String?) -> [String] {
        guard let path else { return [] }
        return path.split(separator: ":").map(String.init)
    }

    /// Trimmed, tilde-expanded absolute directories. Relative entries (such as `.`) are dropped.
    private static func absoluteDirectories(_ directories: [String]) -> [String] {
        directories.compactMap { rawDirectory in
            let trimmed = rawDirectory.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let expanded = NSString(string: trimmed).expandingTildeInPath
            guard expanded.hasPrefix("/") else { return nil }
            return expanded
        }
    }

    /// `FileManager.isExecutableFile` returns true for directories (because of the traverse bit),
    /// so verify the candidate is a regular file or symlink to one.
    private static func defaultIsExecutableFile(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory),
              !isDirectory.boolValue
        else {
            return false
        }
        return FileManager.default.isExecutableFile(atPath: path)
    }
}
