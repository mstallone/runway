import Foundation

/// Reads the current plan and account identity from Claude Code's state file (`.claude.json`),
/// which stays fresher than login-time credential blobs. Returns `nil` on missing, unreadable, or
/// malformed files (logging read/parse errors) so callers fall back to the credential blob.
struct ClaudeProfilePlanReader: Sendable {
    struct Profile: Sendable {
        /// `DefaultAccountObserver.claudeIdentityKey` of the state file's account.
        var identityKey: String?
        /// `nil` keeps the login blob's plan values.
        var plan: (subscriptionType: String?, rateLimitTier: String?)?
    }

    var environment: EnvironmentReading
    var files: TextFileAccessing
    let scope: ClaudeCredentialScope

    func read() -> Profile? {
        let text: String?
        do {
            text = try files.readTextIfPresent(stateFilePath())
        } catch {
            AppLog.warn(LogTag.auth("claude"), "state file unreadable; plan badge falls back to login-time values: \(error.localizedDescription)")
            return nil
        }
        guard let text else { return nil }
        guard let parsed = try? JSONDecoder().decode(
            DefaultAccountObserver.ClaudeStateFile.self, from: Data(text.utf8)
        ) else {
            AppLog.warn(LogTag.auth("claude"), "state file did not parse; plan badge falls back to login-time values")
            return nil
        }
        // A state file without `oauthAccount` is a normal logged-out shape, not an error.
        guard let account = parsed.oauthAccount else { return nil }
        let tier = account.userRateLimitTier?.nilIfEmpty ?? account.organizationRateLimitTier?.nilIfEmpty
        // Only a plan-shaped org type (`claude_max` → "max") may replace the blob's subscriptionType;
        // an unrecognized shape keeps the login value rather than guessing at a family.
        let subscription = account.organizationType?.nilIfEmpty.flatMap { orgType -> String? in
            guard orgType.hasPrefix("claude_") else { return nil }
            return String(orgType.dropFirst("claude_".count)).nilIfEmpty
        }
        // Keep the blob's login-time values when plan fields are absent or unrecognized (such as
        // Team/Enterprise org shapes); a lapsed subscription surfaces through the usage fetch.
        let plan: (subscriptionType: String?, rateLimitTier: String?)? =
            tier != nil || subscription != nil ? (subscription, tier) : nil
        let identityKey = DefaultAccountObserver.claudeIdentityKey(account)
        guard plan != nil || identityKey != nil else { return nil }
        return Profile(identityKey: identityKey, plan: plan)
    }

    /// Claude Code's state file for this scope — inside a custom config dir, but next to (not
    /// inside) the default home: Claude Code keeps the default's state at `~/.claude.json`.
    private func stateFilePath() -> String {
        if case .configDir(let path, _) = scope {
            return "\(path)/.claude.json"
        }
        guard let override = environment.value(for: "CLAUDE_CONFIG_DIR")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        else {
            return "~/.claude.json"
        }
        let isDefaultHome = (override as NSString).expandingTildeInPath
            == (ClaudeAuthStore.defaultClaudeHome as NSString).expandingTildeInPath
        return isDefaultHome ? "~/.claude.json" : "\(override)/.claude.json"
    }
}
