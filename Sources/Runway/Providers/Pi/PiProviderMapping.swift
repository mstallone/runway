import Foundation

/// Maps a pi session log's `provider` field to the Runway card its usage attributes to.
/// Providers without a Runway card (e.g. `nvidia-nim`) are omitted; currently only Claude and Codex
/// consume pi slices.
enum PiProviderMapping {
    /// pi `provider` value → Runway `Provider.id`.
    static let providerToCard: [String: String] = [
        "anthropic": "claude",
        "claude-agent-sdk": "claude",
        "openai-codex": "codex",
        "cursor": "cursor",
        "zai": "zai",
        "zhipu": "zai",
        "google-antigravity": "antigravity",
        "github-copilot": "copilot"
    ]

    /// The Runway card id for a pi provider, or nil when pi used a provider Runway doesn't track.
    static func cardID(forPiProvider provider: String) -> String? {
        providerToCard[provider]
    }
}
