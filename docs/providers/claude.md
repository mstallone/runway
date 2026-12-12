# Claude

Tracks your Claude subscription limits using the login you already have from Claude Code or Claude Desktop.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | 5-hour rolling window usage |
| Weekly | 7-day window usage |
| Sonnet | Separate weekly Sonnet limit (plan-dependent) |
| Fable | Separate weekly Fable limit (model-scoped window from the `limits` array) |
| Extra Usage | Extra-usage credits spent against your monthly cap, displayed in your account's billing currency. Hidden when Extra Usage is turned off on the account. On Enterprise plans, this row is titled **Spend** because it represents the organization's entire monthly bill |
| Rate Limit Resets | One-off usage-limit resets Anthropic grants (for example, a reset for Pro and Max when a model launches), shown as a count (`1 available`) with a colored dot for the soonest deadline. Hover the value for a timeline of each reset's deadline |
| Today / Yesterday / Last 30 Days | Local spend, as cost, tokens, or both (see below) |

When Claude reports your plan name, Runway shows it in the provider's header. Runway prefers the current plan and tier in Claude Code's state file over the copies stored at sign-in, so an upgrade or downgrade shows up without signing in again.

## Rate limit resets

Anthropic occasionally grants free usage-limit resets, for example one reset for Pro and Max subscribers when a new model launches. Using one refills your session and weekly limits right away.

The Rate Limit Resets row counts the resets you have left (`1 available`) with a colored dot for the soonest deadline: blue beyond a week, yellow within a week, red within 48 hours. Hover the value for a floating timeline card listing those resets, soonest first: a numbered color dot, the exact deadline, and the countdown (`Expires in …`). This is the same card Codex and Grok use. A grant with several resets left shows one entry per reset, all with the same deadline. The header includes resets without deadlines. The timeline lists known deadlines and notes how many are missing. A paused grant still counts. Grants past their deadline, or with no resets left, are not counted.

Accounts outside the program read `0 available`, and the card says `You have no rate limit resets`. If Anthropic does not report the program at all for your plan, the row reads **No data**.

The row is on by default and sits in the expanded section, above Usage Trend. It is not pinned to the menu bar.

Runway only shows your resets. It never spends one. To use a reset, run `/rate-limit-options` in Claude Code, or accept it when Claude Code offers it at a usage limit.

Enable **Reset Expiry Reminders** in [Notifications settings](../settings.md#reset-expiry-reminders) for reminders 48 hours, 24 hours, 2 hours, 1 hour, and 15 minutes before a known deadline. Resets sharing a deadline share one reminder showing their count.

## Where credentials come from

Sign in with Claude Code or Claude Desktop. Runway checks these sources and prefers one that can read your subscription usage:

1. The macOS keychain entry Claude Code maintains
2. `~/.claude/.credentials.json` (or `$CLAUDE_CONFIG_DIR/.credentials.json`)
3. Claude Desktop's encrypted login cache, when no working Claude Code login is available
4. The `CLAUDE_CODE_OAUTH_TOKEN` environment variable

**Claude Desktop** support is read-only. Runway decrypts Desktop's current access token using the `Claude Safe Storage` item in your macOS Keychain. It never reads or uses Desktop's refresh token, and never changes Desktop's config, cookies, or Keychain entry, so it cannot invalidate Desktop's session. Runway reads both account-prefixed and unprefixed Desktop token cache keys, and only uses entries that belong to the signed-in Desktop account.

**Keychain reads.** Launch-time and background refreshes never request Claude's Keychain secrets. After launch or a credential change, the card shows a neutral **Connect** action. That manual read is cached in memory for the running session while the item's non-secret metadata is unchanged. Choose **Always Allow** to avoid a dialog on future manual reads. If Desktop's token expires, open Claude Desktop so it can renew the login, then refresh Runway. Several Claude cards share the same cached read. Claude Desktop's `Claude Safe Storage` key is handled the same way: a manual read derives the decryption key and caches it for the rest of the process.

A Claude Code Keychain item stays higher priority than a home-file or Desktop login even before access is approved. Runway reports that approval is needed instead of showing usage from a possibly stale home file or a different Desktop account. If macOS cannot tell whether the item exists (for example while the login keychain is locked), Runway asks you to unlock the keychain.

First-run detection checks Claude Desktop's files and Keychain metadata without requesting the secret. Leftover or corrupt Desktop files, and malformed Claude Code credentials found during a manual read, do not enable Claude by themselves.

If you cancel or deny a Claude Code approval prompt during a manual refresh, Runway stops there. It does not repeat the prompt through a broader lookup or open a Claude Desktop prompt.

**Environment token.** A `CLAUDE_CODE_OAUTH_TOKEN` (usually a long-lived `claude setup-token`) can run the model but cannot read your Session and Weekly limits, and it often lingers in your shell. When a real keychain or file login is present, Runway uses that login for the live meters and keeps the environment token as a fallback. If the environment token is your only credential (a headless setup), it is used on its own and the spend tiles still load from local logs.

If one source holds an expired or locked-out token, Runway falls back to the others, so signing in again with `claude` is picked up on the next refresh without restarting Runway.

**Token renewal.** Claude Code owns its login, and Runway defers to it. When a stored token has already been expired for a while, so no live Claude Code session can be mid-rotation, Runway renews it the same way Claude Code would and writes the rotated credential back to the store it came from (the Keychain item or `.credentials.json`), keeping one token chain. Two apps rotating the same login independently can trip the server's token-reuse protection and sign you out everywhere, so Runway only renews after expiry, only after verifying it can write the result back, and never for Claude Desktop's login. If renewal is not possible (a guard declines, or the refresh token itself is revoked), the live Session and Weekly meters pause and the Claude header shows **"Claude login needs renewal"**. Open Claude Code so it mints a fresh login, then refresh Runway. The local spend tiles keep working, and unavailable meters become one compact renewal message. To turn renewal off:

```sh
defaults write com.mattstallone.runway runway.claude.disableTokenRefresh -bool true
```

## The spend tiles

Today, Yesterday, and Last 30 Days are computed locally. Runway reads the Claude Code session logs under `~/.claude/projects/` (or `$CLAUDE_CONFIG_DIR`). Symlinks are followed, so a projects folder linked into a synced location is read too. Claude usage from the [pi](https://github.com/earendil-works/pi) coding agent counts too. Runway reads pi's session logs under `~/.pi/agent/sessions/` (or `$PI_CODING_AGENT_SESSION_DIR`) and folds any Claude usage there into the same tiles and trend. pi records its own per-message cost, so those dollars come from pi and are not re-estimated. Cowork (the Claude desktop app's agent mode) writes the same logs into per-session folders under `~/Library/Application Support/Claude/local-agent-mode-sessions/`, and Runway scans those as well. Persisted `claude -p` runs count too. Runs made with `--no-session-persistence` cannot appear because Claude writes no session log for them. Advisor work recorded inside a message is counted once under the advisor's own model. The parent's main-model totals are kept separate, and ordinary iteration details are not counted again. A log's recorded fast or standard speed controls its price. Runway does not infer speed from the event date.

Days are grouped in your Mac's local time zone. Each period is one tile showing cost and tokens together (`$4.08 · 1.2M tokens`). A day with no usage reads **No data**. The dollars are estimated from token counts at API rates using the shared [model pricing](../pricing.md). The token counts are measured. No log data leaves your Mac. The spend tiles also load when there is no Claude OAuth login (for example an API-key gateway) as long as the local logs exist. The header then shows **Not logged in** because Session and Weekly cannot load.

## Multiple accounts

If you keep more than one Claude login on this Mac using custom config dirs (separate `CLAUDE_CONFIG_DIR` homes, each with its own sign-in), Runway finds them at launch and gives each account its own card, with its own limits, plan, and spend tiles. A custom dir signed into the same account as your main login does not become a second card. Its session logs count into the main card's spend tiles.

With one account, the default name is "Claude". With multiple accounts, every card includes its account email (for example "Claude — dev@example.com"), including the first card. An organization name appears after the email when available. If two accounts still have the same label, Runway adds a short stable account code. If the only login lives in a custom config dir, it is the sole Claude card. Right-click a card and choose **Rename…** (or use the Name field in Customize) to name it yourself. A card only shows while its login is still found on this Mac. Log it out or delete the dir and the card disappears, keeping its customization and history in case it returns. Turn a card off like any provider in Customize.

An ambient `CLAUDE_CODE_OAUTH_TOKEN` cannot identify its account. When a separate account card is also discovered, default-home local spend stays available under a "Claude — Environment Token" card. A leftover Claude state file, or a malformed or tokenless stored credential beside it, does not lend an old account name to that card.

In the [CLI](../cli.md) and [local API](../local-http-api.md), extra cards appear under ids like `claude@ab12cd34`. Requesting `claude` returns every Claude card.

## Troubleshooting

- **"Not logged in"**: run `claude` to sign in, then refresh. If local session logs exist, the spend tiles still show. Unavailable Session and Weekly bars become one compact login message until you sign in.
- **"Claude Code login found"** (neutral key glyph / **Connect** button): the login exists but has not been loaded this session. Connect, and choose **Always Allow** if macOS asks for access to `Claude Code-credentials`.
- **"Keychain access to the Claude Code login was declined"**: a manual read was denied. Refresh and choose **Always Allow** when macOS asks.
- **"Claude Code credentials couldn't be checked"**: unlock your login keychain, then refresh.
- **"Claude Desktop login found"** (neutral): connect, and choose **Always Allow** if macOS asks for access to `Claude Safe Storage`.
- **"Keychain access to the Claude Desktop login was declined"**: a manual read was denied. Refresh and choose **Always Allow** when macOS asks.
- **"Claude Desktop login is stale"** (amber warning): open Claude Desktop so it can renew the login, then refresh.
- **"Claude login needs renewal"** (amber warning): every stored login has an expired or revoked token, and Runway's own renewal could not recover it (usually the refresh token itself is revoked). Open Claude Code, then refresh. The spend tiles keep working.
- **"Re-login for live usage"** (amber warning): your saved login can authenticate for inference but cannot read your subscription limits, because it lacks `user:profile` access (an inference-only token from `claude setup-token`). Run `claude` and sign in again with your Claude account, then refresh. The spend tiles keep working.
- **"Rate limited by Anthropic"** (amber warning): the usage API is throttling Runway. It keeps the last values, shows when it will retry, and backs off. The kept values show their real last-updated time, so the card is tagged **Outdated** once they are more than about ten minutes old. A reset whose deadline passes while the last values are showing drops out of Rate Limit Resets. A different login starts with a fresh cache and cooldown. This is the one header warning you cannot click to refresh, because manual refreshes extend the block. See [Rate limits right after launch](#rate-limits-right-after-launch) for what a relaunch keeps.
- **Spend tiles show "No data"**: Runway found no Claude Code logs in the last 30 days. If your logs live somewhere custom, set `CLAUDE_CONFIG_DIR` so both Claude Code and Runway look in the same place.

## Under the hood

`GET https://api.anthropic.com/api/oauth/usage` with the selected OAuth token for regular refreshes. After a successful usage read, Runway checks `GET https://api.anthropic.com/api/oauth/usage?cedar_ember=1&skip_spend=1` for reset grants (`cedar_ember`) on an hourly cadence per login, matching Claude Code's request and User-Agent (`claude-cli/<version> (external, cli)`, detected from the locally installed `claude` CLI when available or falling back to a built-in version floor). Keeping reset grants on an hourly cadence avoids Anthropic's stricter rate limits on `cedar_ember` polls, and a failure there only affects the Rate Limit Resets row, never the usage bars. If the very first grants read fails with a non-429 error, Runway retries on the next refresh until it gets an answer; if `cedar_ember` returns HTTP 429, Runway backs off for an hour. An already-expired token gets one guarded renewal at the token endpoint (`POST https://platform.claude.com/v1/oauth/token`, Claude Code's own public client), with the rotated credential written back to its store. If a token is expired or revoked and renewal declines, Runway tries the next credential source, and when none is left it shows the renewal notice over the local spend tiles.

When the 5-hour session window has no usage yet, the Session row shows **Not started**. Hover it for an explanation.

When Weekly is Always Visible and exhausted, the dashboard replaces its bar with **Usage Exhausted** and its reset time (matching your Reset Times setting, with the complementary format on hover), and temporarily hides the other Always Visible bars until a refresh reports available usage. On Demand rows and saved settings are preserved. See [Dashboard](../dashboard.md) for details.

### Rate limits right after launch

The values Runway keeps during a rate limit live in memory, so a relaunch starts without them. If Anthropic rate-limits the first fetch after launch, Runway keeps the limits it loaded from its saved snapshot and shows them under the same notice. It does this only when all of these hold:

- The saved snapshot is marked with the account that produced it, and that is the account this card was built for at launch.
- The login that was rate-limited is the one Claude Code's state file describes: this home's own Keychain item, or its `.credentials.json` when there is no Keychain item.
- That state file still names the same account when the login is read.

Runway does not ask Anthropic which account a token belongs to, so these checks use only files already on your Mac. They show that the state file has not changed since the snapshot was saved, not that the token belongs to that account. A Claude Desktop login, a login tried after another one was rejected, a `CLAUDE_CONFIG_DIR` home borrowing the default home's Keychain item, a card whose account could not be read at launch, and a snapshot with no account mark all get the plain rate-limit status with no limits. If the state file names a different account, the saved limits are dropped until the next launch.

Only limit windows with a reset time still in the future are kept (Session, Weekly, Sonnet, Fable). Extra Usage and a Session that has not started have no reset time, so they are not kept and read "No data" until a fetch succeeds. If the saved snapshot recorded Extra Usage as turned off, the row stays hidden instead. A kept window disappears once its reset time passes.

Rate Limit Resets follows the same rule for each reset. Resets whose deadline is still ahead are kept, and each drops out when its deadline passes. A reset with no deadline is not kept, so the row can show fewer resets than you have until a fetch succeeds. With none left to keep, the row reads "No data". Kept resets do not start a new expiry reminder until a fetch succeeds, and a reminder you already received is not sent again. Spend tiles are always recomputed from local logs. The first successful fetch replaces the saved limits.

Kept limits keep the time they were last fetched. The card's **Outdated** tag, the local API and CLI `fetchedAt`, and the iCloud snapshot all report that time, however many relaunches and rate limits happen in between.

If this account is pinned and its login becomes unavailable, its menu-bar icon stays visible but faded, with no usage values, until a refresh confirms a usable login. See [Menu Bar](../menu-bar.md#login-unavailable).
