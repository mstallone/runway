# Privacy

Runway collects no product analytics or usage statistics. It has no analytics or crash-reporting service, creates no analytics identifier, and sends no app-use events, refresh summaries, error categories, or crash reports.

On the first launch after upgrading from a version that included analytics, Runway deletes the retired analytics identifier and counters that version stored locally.

Provider usage stays on your Mac except for the network requests needed to read each provider's limits, and the optional services described below, which you can turn off. Provider HTTP requests use an ephemeral session with no URL cache, so responses are not written to macOS's disk URL cache, and responses cached by earlier versions are cleared on launch.

## Credentials stored on this Mac

Runway reads credentials that provider tools already keep on your Mac.

- **Codex, Cursor, Copilot, Muse:** read-only. Runway never refreshes these logins and never writes their Keychain items, databases, or credential files. Each tool owns its own login and token rotation.
- **Claude Code:** Runway never writes Claude Code's Keychain item or `.credentials.json` except in one guarded case. When a stored token has already been expired for a while, so no live Claude Code session can be mid-rotation, Runway renews it and writes the rotated credential back to the same store, keeping one token chain. See [Claude](providers/claude.md) for the rules and the switch that turns this off.
- **Claude Desktop:** read-only. Runway can ask macOS for permission to use the `Claude Safe Storage` Keychain item so it can decrypt Desktop's current access token. It never uses Desktop's refresh token and never modifies Desktop's config, cookies, or Keychain data.
- **Grok and Kimi:** Runway refreshes these tokens and saves them back to the same credential files their CLIs use, replacing each file atomically and restricting it to your macOS account (owner read and write only).
- **Antigravity:** Runway runs `agy -p "/usage"` locally for quota pools and reads token counts and model names from local conversation transcripts (`~/.gemini/antigravity-cli/brain` and `~/.gemini/antigravity/brain`). It never reads Antigravity's Keychain item, refreshes Google OAuth tokens, caches Antigravity credentials, or uploads raw transcript text.
- **Muse Code:** Runway reads the Meta developer dashboard’s teams and subscription-quota JSON APIs with its existing browser session cookie from Chrome, Arc, Brave, Edge, or Firefox. Firefox cookie databases are read-only and require no Keychain access. Browser cookies stay in memory and are sent only to HTTPS `dev.meta.ai`; the Muse CLI login is not read, and no API keys are minted or model calls made.

## Other network requests

Besides the provider API calls, Runway fetches public [model price lists](pricing.md) about once an hour from `raw.githubusercontent.com`, `models.dev`, and this project's GitHub Pages. These are plain downloads of public data and carry no usage, log, or account information. Spend tiles are computed from local CLI logs on your Mac. No log data leaves it.

Release builds also check the signed update feed. See [Updates](updates.md).

## Local usage cache

To avoid re-reading unchanged Antigravity, Claude, Codex, Grok, Muse, and pi logs after every relaunch, Runway keeps parsed usage events in `~/Library/Application Support/Runway/log-scan-cache/`. These records hold the usage metadata needed for local totals, including any per-event cost a provider recorded, but not raw JSONL lines or conversation text.

The cache is private to your macOS account and is never sent to a provider or iCloud. Runway drops old source-file records as the scan window advances and removes identity caches unused for 35 days. Pricing runs after the cache is read, so computed totals are not stored in it.

## iCloud Sync

iCloud Sync is on by default. You can turn it off in Settings. With [iCloud Sync](icloud-sync.md) on, Runway writes normalized daily tokens, spend, and model totals to its private CloudKit database, plus each device's latest rendered usage snapshot (current quotas, plans, balances, and refresh errors). Your own devices use this data to show one combined summary and live usage. It stays inside your iCloud account and is never visible to Runway's developers or any provider. Credentials, raw provider responses, and raw logs are never written there. Turning sync off deletes this device's record from iCloud.

## Local diagnostics

Runway writes a redacted diagnostic log on your Mac. It is never uploaded automatically. See [Logging](logging.md).
