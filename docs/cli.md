# Command-Line Interface

Runway ships a `runway` command for both humans and scripts. It never launches or leaves the menu-bar app running.

- **In a terminal (TTY):** `runway` renders a graphical dashboard with provider cards (always grouping multi-account providers together), smooth progress bars with pace markers, reset countdowns, exhausted-account rows, and usage trend charts. Expanded trend charts show the unit in the peak caption and only the number on the vertical axis. When cached data is missing, stale, or bypassed with `--force`, an interactive terminal displays a transient live loading indicator (`Refreshing N providers (done/total)…`) on stderr until the refresh completes and then renders the fresh dashboard.
- **When piped or given `--json`:** `runway` prints the [`/v1/limits`](local-http-api.md#get-v1limits) JSON and exits. That output contains scalar limits and balances, not UI rows, colors, subtitles, charts, or spend-history tiles.
- **Interactive live TUI (`--watch`):** opens a full-screen alternate-screen dashboard immediately (displaying cached cards while refreshing stale or forced providers in the background with live progress in the header), with live countdown ticks, automatic cache refreshes, card selection, On Demand expansion, and an Inspect drawer.

```sh
runway                 # graphical dashboard in a terminal; /v1/limits JSON when piped
runway --all           # graphical dashboard with every card expanded (spend, charts, resets)
runway --watch         # interactive full-screen TUI
runway codex           # one provider (graphical on TTY, JSON when piped)
runway codex --json    # always print /v1/limits JSON
runway codex --force   # refresh through the shared provider engine, cache, print, exit
```

## Options

| Flag | Behavior |
| --- | --- |
| `-w`, `--watch` | Launch the interactive full-screen TUI (requires an interactive TTY; cannot be combined with `--json`). |
| `-a`, `--all` | Expand all cards to show On Demand metrics (spend, Usage Trend charts, Rate Limit Resets). |
| `--json` | Force `/v1/limits` JSON output even in an interactive terminal. |
| `--force` | Refresh even when the shared five-minute cache is still fresh. |
| `--no-color` | Disable ANSI colors (the standard `NO_COLOR` environment variable and `TERM=dumb` are also respected). |
| `-v`, `--version` | Print the installed Runway version. |
| `-h`, `--help` | Show usage help. |

## Interactive TUI (`--watch`) keys

- `↑` / `↓` or `j` / `k` (plus `PgUp` / `PgDn`, `Home` / `End`, `g` / `G`): select a card and scroll the viewport
- `Ctrl-D` / `Ctrl-U` or `]` / `[`: scroll half a page through the dashboard with selection following the viewport (or line-by-line within a tall expanded card, or scroll the Inspect drawer when its content overflows)
- `Enter` or `Space`: expand or collapse the selected card's On Demand metrics
- `i`: toggle the bottom Inspect drawer (pace projections, estimated run-out, complementary reset time, per-model spend bars with counts like `1 token` or `2 tokens`, reset-credit expiries)
- `e`: expand or collapse all cards
- `m`: toggle **Left** / **Used** display mode (view-only; does not modify app settings)
- `t`: toggle **Countdown** / **Exact Time** reset format (view-only; does not modify app settings)
- `r`: force refresh through the shared cache
- `q`, `Esc`, or `Ctrl-C`: restore the terminal and exit (`Esc` closes the Inspect drawer first if open)

## Shared cache and Keychain behavior

The command and the app share the same providers, auth stores, pricing, refresh coordinator, and snapshot cache. A normal read reuses snapshots checked less than five minutes ago and refreshes missing or stale ones. Warm CLI reads also reuse a five-minute `lstat`-fingerprinted account-discovery cache (validated against environment overrides, candidate directory lists in `~` / `~/.config`, account state/auth/config markers, and `login.keychain-db`, with no credentials stored). On a fresh install before the menu-bar app has run, a bare `runway` runs the same local-only credential check read-only (falling back to Claude, Codex, and Cursor if none are detected) without mutating app settings. While Anthropic rate-limits Claude, a read returns the kept limits with the `fetchedAt` of their last real fetch, a past `expiresAt`, and `stale: true`. The command still asks at most once per five minutes. `--force` skips both freshness checks and writes successful results to the same cache.

`--force` is not a full substitute for the app's manual refresh. Nobody is watching a terminal command, so it never opens a macOS Keychain approval dialog. It also cannot inherit one: `runway` is a separate executable with its own signature, and macOS grants Keychain access per binary. A provider whose credential lives only in a protected Keychain item still works through the snapshot the app writes, within its five-minute freshness window. A forced or stale read of that provider reports it as unavailable. Credentials never appear in the output.

A provider argument matches by plain string comparison, the same as the [local HTTP API](local-http-api.md). An exact provider ID names that provider. A family ID (`claude`, `codex`) names every account card of that family. With one account, the family ID names that one card. The output contains every matched provider. An ID that names nothing exits with an error.

## Install on `PATH`

In Runway, open **Settings → Advanced → Command Line** and click **Install…**. After the macOS administrator prompt, `runway` is available in new terminal sessions. The installed symlink points to the signed helper inside Runway, so app updates also update the command.

Exit codes: `0` success (and normal quit from `--watch`, which displays provider warnings inline), `2` invalid arguments or unknown provider, `4` refresh or local read failed in one-shot mode.
