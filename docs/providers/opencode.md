# OpenCode

Tracks your OpenCode-hosted usage: the **Go** subscription and the **Zen** pay-as-you-go gateway. Go plan windows come from OpenCode's usage API. Spend tiles and the usage trend come from OpenCode's logs on your Mac.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | Go usage in the rolling 5-hour window, as a percent, with the reset countdown |
| Weekly | Go usage this week, as a percent (resets Monday UTC) |
| Monthly | Go usage this billing cycle, as a percent |
| Today / Yesterday / Last 30 Days | Local cost and tokens across all your OpenCode-hosted usage (Go and Zen) |
| Usage Trend | Daily tokens for today and the previous 30 days. Idle windows show **No data**. |

When you have the Go subscription, Runway shows "Go" in the provider's header.

The Session, Weekly, and Monthly meters are account-wide, the same percents the OpenCode dashboard shows, including usage from other machines. If you only use the Zen gateway (no Go subscription), the cap meters are hidden and you see the spend tiles.

## Where credentials come from

Use OpenCode as usual. Runway reads the `opencode-go` API key from OpenCode's local data directory (`~/.local/share/opencode`, or `$OPENCODE_DATA_DIR` / `$XDG_DATA_HOME` if set) and sends it as a Bearer token to the usage API. There is no login prompt and no token to paste. Runway only reads OpenCode's login. It never writes or refreshes it. Spend tiles read the local SQLite logs in that same directory.

OpenCode 1 (every 1.x release) keeps the key in `auth.json`. OpenCode 2 keeps it in its local databases. When OpenCode 2 first opens a database that an older version created, it copies `auth.json` into it and leaves the file behind. A database OpenCode 2 creates itself never reads the file. Either way Runway reads the database from then on and ignores the file for it. Logging out of Go in OpenCode 2 is respected. A database OpenCode 2 has not opened yet still uses `auth.json`.

## The meters and spend tiles

Go meters are percents from `GET https://opencode.ai/zen/go/v1/usage`, OpenCode's own accounting. Each spend tile shows cost and tokens together (`$4.08 · 1.2M tokens`). Those dollars come from the per-message cost OpenCode records for its hosted gateways on this Mac, so they can be lower than account-wide Go usage. A period with no recorded local usage reads "No data". If the usage API rejects the key, the spend tiles and trend still load from your logs, and the card shows the rejection as a notice in place of the Go meters. Any other failure of that request (no connection, a server error, an unreadable response) is an error for the whole card: the last loaded meters and tiles stay on screen and Runway retries shortly. Codex usage that goes through OpenCode's ChatGPT OAuth login is attributed to the Codex card, not these spend tiles. No log data leaves your Mac.

While the rolling 5-hour session window has no usage in it, the Session row shows **Not started**. Hover it for an explanation. Once the window is running, the row shows the countdown to its reset. That includes a session that has used less than 1%, which still reads 0% because OpenCode reports whole percents.

## Troubleshooting

- **No Session / Weekly / Monthly meters**: those are Go-plan windows. You see them when you are logged into OpenCode Go and the key has an active subscription. Zen-only users see the spend tiles instead.
- **"OpenCode Go key was rejected"**: the local key was not accepted. Log into OpenCode Go again. Spend tiles from your local logs still show.
- **"No OpenCode Go subscription on this key"**: the key is valid but this account is not on Go. The spend tiles still work if you use Zen locally.
- **"Couldn't read OpenCode's saved login"**: `auth.json` exists but is unreadable or not valid JSON. Runway does not treat that as a logout. Check its permissions, or log into OpenCode Go again. If you have local usage, the spend tiles still show without the Go meters.
- **OpenCode was not turned on automatically**: first-launch detection turns it on when it finds a Go key or hosted usage in a readable database. A database that could not be read at that moment does not count. Turn the provider on in **Customize**.
- **Spend tiles show "No data"**: Runway needs OpenCode's local database at `~/.local/share/opencode/opencode*.db`. Run an OpenCode session, then refresh.
- **"Couldn't read OpenCode's local database"**: the database or data directory exists but could not be read this refresh. If only the usage logs could not be read and you are on Go, the percent meters still refresh. If the Go login could not be read from a database, what happens depends on the last refresh:
  - **The database your Go key came from on the last refresh cannot be read**: the refresh always fails, the last loaded card (meters and tiles) stays on screen, and Runway retries shortly. That holds even when another channel's database has a Go key or `auth.json` is also unreadable: Runway does not switch to a different key. The card recovers by itself once the database can be read.
  - **Any other case** (you do not use Go, Runway just launched, or the database that had your key was read and no longer has one because you logged out, while some other database is unreadable): the spend tiles still load from the databases that can be read, without the Go meters. Right after a launch a Go user can therefore see one refresh without meters; they return on the next refresh that can read the login.
  - **Nothing can be read at all**: the card shows this error.

  Quit OpenCode and refresh. If it persists, check the permissions on `~/.local/share/opencode`.

## Under the hood

Go windows: `GET https://opencode.ai/zen/go/v1/usage` with the `opencode-go` key as `Authorization: Bearer …`. The response is `{ usage: { rolling, weekly, monthly } }`, each with `percent` and `resetsAt`. A rolling window without a valid `resetsAt` is treated as an invalid response. A weekly or monthly window without one keeps its meter, shows no countdown, and logs a warning. For an untouched rolling window OpenCode reports a placeholder `resetsAt` one full period (5 hours) after the request. Runway drops that placeholder when the reported usage is 0 and the reset is within 2 seconds of a full period from the response's `Date` header, which is what makes the Session row read "Not started". When the response has no usable `Date` header, Runway uses its own clock instead and accepts a reset that is a full period from any moment between sending the request and receiving the response (plus the same 2 seconds). A session that starts inside that margin (2 seconds with the header, the length of the request without it) can read "Not started" until the next refresh. Weekly and monthly resets are always kept. A 401 is a rejected key. A 403 `EntitlementError` means no Go subscription.

Spend tiles and trend: assistant-message `cost` and token fields from every `opencode*.db` in the data directory. OpenCode partitions its database by release channel (stable is `opencode.db`, the preview line is `opencode-next.db`), so all channels are combined. Both `opencode-go` (Go) and `opencode` (Zen) count. OpenCode 1 logs to the `message` table and OpenCode 2 to `session_message`. Both are read, and completed context compactions count too. An OpenCode 2 reply that is still in progress is counted once it finishes. OpenCode 2 copies old messages into the new table under the same ID, so each message is counted once, from its original row. Read-only.

Go key: each `opencode*.db` is asked in turn, the stable `opencode.db` first and other channels in name order, and the first key found is used. On the first refresh after a launch there is no earlier refresh to compare with, so if the stable database cannot be read then, another channel's key answers. A database whose `migration` table lists `20260805200742_import_legacy_credentials` has been taken over by OpenCode 2: Runway reads the current `opencode-go` row of its `credential` table (the row OpenCode itself treats as current) and nothing else. Any other database uses `auth.json`, then its own `credential` table if the file has no `opencode-go` entry. The table existing is not the signal: OpenCode 1.18 already creates it, empty. With no database, `auth.json` is read. One consequence: while a database that OpenCode 2 never opened sits beside an upgraded one, `auth.json` still counts for it, so a key you logged out of in OpenCode 2 can keep being used until that old database is removed.

When Weekly is Always Visible and exhausted, the dashboard replaces its bar with **Usage Exhausted** and its reset time (matching your Reset Times setting, with the complementary format on hover), and temporarily hides the other Always Visible bars until a refresh reports available usage. On Demand rows and saved settings are preserved. See [Dashboard](../dashboard.md) for details.

If this account is pinned and its login becomes unavailable, its menu-bar icon stays visible but faded, with no usage values, until a refresh confirms a usable login. See [Menu Bar](../menu-bar.md#login-unavailable).
