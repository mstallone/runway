# Antigravity

Tracks pool quotas for Antigravity through the installed `agy` CLI (`agy usage --json`, falling back to `agy -p "/usage"` on older CLI builds).

## What it tracks

Antigravity has two shared quota pools, and each pool has a rolling 5-hour window and a weekly window:

| Metric | Meaning |
|---|---|
| Session | The shared Gemini pool (Pro and Flash draw from the same quota), rolling 5-hour window |
| Weekly | The same Gemini pool's weekly window |
| Claude | The shared non-Gemini pool (Claude, GPT, and others), rolling 5-hour window |
| Claude Weekly | The same non-Gemini pool's weekly window |
| Usage Trend | Daily tokens for today and the previous 30 days. Idle windows show **No data**. (On Demand) |
| Today / Yesterday / Last 30 Days | Local token counts and estimated API-rate spend for each period (On Demand), also rolled into **Total Spend** |

Gemini Pro and Gemini Flash are one pool, so Runway shows one meter per window instead of separate Pro and Flash meters. That pair is named Session and Weekly to match the other providers. Every non-Gemini model shares the second pool, shown under the Claude name. Token counts and estimated dollar spend come from local conversation transcripts on your Mac and are priced via Runway's shared pricing catalog (see [Model Pricing](../pricing.md)).

When a pool's 5-hour window has no reset timestamp yet (`agy` reports epoch zero), that meter reads **Not started** instead of a reset countdown. Hover it for an explanation. Weekly meters with no reset timestamp yet show their percentage without a countdown.

## Where usage comes from

Runway invokes `agy usage --json` (falling back to `agy -p "/usage"` on older `agy` binaries) and parses its output. Runway does not read Antigravity's Keychain item, inspect running language-server processes, or call Google's OAuth or Cloud Code endpoints itself. Google's terms do not allow third-party apps to use the Antigravity login directly, and `agy` is the only supported way to read usage. Without the `agy` CLI, Runway cannot show Antigravity usage.

To locate `agy`, Runway checks:

1. Your process `PATH`,
2. Your login shell's `PATH`,
3. Standard install directories (`~/.local/bin`, `/opt/homebrew/bin`, `/usr/local/bin`).

On first launch, Antigravity is auto-enabled when the `agy` executable is found in one of those locations.

## Troubleshooting

- **"Antigravity CLI (`agy`) not found…"**: install the `agy` CLI and make sure it is executable on your `PATH` (or in `~/.local/bin`, `/opt/homebrew/bin`, or `/usr/local/bin`), then refresh.
- **"Antigravity is not signed in…" / "Antigravity sign-in expired…"**: run `agy` in a terminal to sign in again, then refresh.
- **"Couldn't read Antigravity usage from `agy`…"**: `agy` succeeded, but its output format did not contain any recognizable quota rows. Try updating `agy` and refreshing, or check the diagnostic log.
- **"Antigravity usage is temporarily unavailable…"**: `agy` timed out or exited with a transient error. Refresh again shortly.
- **A meter shows "No data"**: that pool or window was not present in the latest `agy` usage output. The other meters still update.
- **No separate Gemini Pro and Flash meters**: both models draw from the shared Gemini pool, shown as `Session` and `Weekly`.
- **Quotas look full after heavy use**: the 5-hour windows reset on a rolling basis and the weekly windows once a week. The reset time is on each meter.

## Under the hood

Runway spawns `agy usage --json` (with `AGY_CLI_DISABLE_AUTO_UPDATE=true` and a 20-second timeout) to read structured `command.data.groups[].buckets[]` quotas (`remaining_fraction` and ISO-8601 `reset_time`). If an older `agy` binary rejects the `usage` subcommand, Runway automatically falls back to `agy -p "/usage"` and parses its tab-separated or space-aligned table output. Remaining fractions/percentages convert to percent used, and Unix epoch zero reset timestamps (`1970-01-01T00:00:00Z`) map to an unset reset time.

In parallel, Runway scans `~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl` (and `~/.gemini/antigravity/brain/<id>/.system_generated/logs/transcript.jsonl` if present) incrementally with an on-disk parse cache. Unchanged transcripts are skipped, active transcripts tail-parse only newly appended lines, and `CHECKPOINT` compaction steps inherit the conversation's active model. Token buckets (`input_tokens`, `cache_read_tokens`, `output_tokens`) are disjoint and priced locally per model.

When Weekly is Always Visible and exhausted, the dashboard replaces its bar with **Usage Exhausted** and its reset time (matching your Reset Times setting, with the complementary format on hover), and temporarily hides the other Always Visible bars until a refresh reports available usage. On Demand rows and saved settings are preserved; independent model pools affect only their own session bar. See [Dashboard](../dashboard.md) for details.

If this account is pinned and its CLI or login becomes unavailable, its menu-bar icon stays visible but faded, with no usage values, until a refresh succeeds. See [Menu Bar](../menu-bar.md#login-unavailable).
