import Foundation
import Security

/// The sole writer to a foreign credential store, used by token renewal to persist a rotated
/// Claude credential back to its source store. Other consumers use the read-only `KeychainReading`.
///
/// Patches raw JSON in place so unmodeled fields survive intact. Output is single-line minified
/// JSON because `/usr/bin/security` hex-encodes multi-line values on write, which Claude Code
/// rejects as an invalid login.
struct ClaudeCredentialWriteBack: Sendable {
    private static let helperPath = "/usr/bin/security"

    var stdinRunner: any StdinProcessRunning = SystemProcessRunner()
    var helperIsSilentlyAuthorized: @Sendable (String, String?) -> Bool = PartitionWallFallbackReader.helperIsSilentlyAuthorized

    /// Whether the write path to this item is verified before a refresh token is consumed: the
    /// security helper is the only writer (see `writeKeychain`), and its silent authorization is
    /// checkable up front, so it is the precondition renewal requires.
    func canWriteKeychain(service: String, account: String) -> Bool {
        helperIsSilentlyAuthorized(service, account)
    }

    /// Replace exactly the rotated fields inside the raw credential JSON, preserving everything
    /// else (top-level and within `claudeAiOauth`). Returns minified single-line JSON.
    static func patchedBlob(
        original: String,
        accessToken: String,
        refreshToken: String?,
        expiresAt: Double?
    ) -> String? {
        guard var root = (try? JSONSerialization.jsonObject(with: Data(original.utf8))) as? [String: Any],
              var oauth = root["claudeAiOauth"] as? [String: Any]
        else {
            return nil
        }
        oauth["accessToken"] = accessToken
        if let refreshToken {
            oauth["refreshToken"] = refreshToken
        }
        if let expiresAt {
            // Claude Code stores epoch milliseconds as an integer; keep that shape.
            oauth["expiresAt"] = Int64(expiresAt)
        }
        root["claudeAiOauth"] = oauth
        guard let data = try? JSONSerialization.data(withJSONObject: root),
              let text = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return text
    }

    /// Writes the credential blob via `/usr/bin/security -i` over stdin (keeping secrets out of argv).
    ///
    /// Must use the helper rather than in-process `SecItemUpdate`: securityd rewrites an item's
    /// partition list to the writer's partition (`teamid:`), evicting `apple-tool:` and locking
    /// Claude Code's `security`-based tooling out of its own credential.
    func writeKeychain(service: String, account: String, blob: String) -> Bool {
        guard helperIsSilentlyAuthorized(service, account) else { return false }
        let command = "add-generic-password -U -a \"\(Self.escaped(account))\" -s \"\(Self.escaped(service))\" -w \"\(Self.escaped(blob))\"\n"
        guard let result = try? stdinRunner.run(
            executable: Self.helperPath,
            arguments: ["-i"],
            stdin: command,
            timeout: 5
        ), result.succeeded else {
            AppLog.warn(.keychain, "helper credential write failed for service '\(service)'")
            return false
        }
        return true
    }

    /// Escapes quotes and backslashes for `security -i`'s double-quoted argument lexer (single-line JSON).
    private static func escaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
