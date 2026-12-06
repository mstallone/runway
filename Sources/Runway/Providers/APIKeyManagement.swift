import Foundation

/// State of a provider's user-supplied API key (config file takes precedence over environment):
/// - `notSet`: absent from both config file and environment.
/// - `fromEnvironment`: present in environment only.
/// - `saved`: saved in the config file with no environment key.
/// - `overrideActive`: saved in the config file, overriding an environment key.
enum APIKeyStatus: Sendable, Equatable {
    case notSet
    case fromEnvironment
    case saved
    case overrideActive
}

/// A `ProviderRuntime` backed by a user-supplied API key (OpenRouter, Z.ai). Delegates directly
/// to its auth store so edits write the same config file the store reads.
@MainActor
protocol APIKeyManaging: ProviderRuntime {
    var apiKeyStatus: APIKeyStatus { get }
    /// Effective key in use (config > env), or `nil` when unset.
    func currentAPIKey() -> String?
    /// Persists `key` to the provider's config file, overriding any environment variable.
    func saveAPIKey(_ key: String) throws
    /// Removes the saved key, falling back to any environment key or `notSet`.
    func deleteAPIKey() throws
}
