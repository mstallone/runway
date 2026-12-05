# Z.ai

Tracks [Z.ai](https://z.ai) (Zhipu AI) GLM Coding Plan usage quotas.

## What it tracks

| Metric | Meaning |
|---|---|
| Session | 5-hour rolling window token usage (percentage) |
| Weekly | 7-day rolling window token usage (percentage) |
| Web Searches | Monthly web-search, web-reader, and Zread calls (used / limit) |
| Rate Limit Resets | Banked Session and Weekly usage-limit resets, shown as a count (`2 available`) with a colored dot for the soonest expiry. Hover the value for a timeline of each reset's expiry (read-only) |

When Z.ai reports your plan name, Runway shows it in the provider's header.

## Where credentials come from

Z.ai has no companion CLI or app that Runway can reuse a credential from, so you supply an API key. Runway reads it from the first place it finds one, in this order:

1. `~/.config/runway/zai.json`: `{"apiKey":"…"}` (the file Settings writes to)
2. `~/.config/zai/key.json`
3. The `ZAI_API_KEY` environment variable
4. The `GLM_API_KEY` environment variable (the legacy Zhipu name)

You can also add and rotate the key from **Settings → API Keys**. Either way, nothing leaves your Mac except the same API calls Z.ai's own subscription UI makes.

## Setup

1. [Subscribe to a GLM Coding plan](https://z.ai/subscribe) and get your API key from the [Z.ai console](https://z.ai/manage-apikey/apikey-list).
2. Add the key to Runway via **Settings → API Keys**, or export it:

```bash
export ZAI_API_KEY="YOUR_API_KEY"
```

3. Z.ai appears on the dashboard, and in the menu bar after you star a metric, on the next refresh.

## Under the hood

Three undocumented internal endpoints Z.ai's own subscription UI uses:

- `GET https://api.z.ai/api/biz/subscription/list`: plan name (best-effort; a failure here does not blank the meters).
- `GET https://api.z.ai/api/monitor/usage/quota/limit`: the quota meters.
- `GET https://api.z.ai/api/biz/customer-package-reset/list?targetType=PERSONAL`: banked Session (`fiveHourResets`) and Weekly (`weekResets`) resets (best-effort, read-only; Runway never spends a Z.ai reset). Expiry timestamps are parsed in UTC+8 and sorted earliest first. If this call fails or returns an unreadable body, the row is omitted rather than shown as `0 available`. A successful empty list reads `0 available`. The row starts enabled on demand (in the expanded section) and unpinned. Enable **Reset Expiry Reminders** in [Notifications settings](../settings.md#reset-expiry-reminders) for reminders before a reset expires, and use the reset on z.ai before it expires.

The quota response carries a `limits` array. Each `CREDIT_LIMIT` entry (called `TOKENS_LIMIT` in older responses) is a percentage quota window. Its window length decides which meter it feeds (sub-daily → Session, multi-day → Weekly). A `TIME_LIMIT` entry is the monthly web-search count. Reset times come back as epoch milliseconds. Missing required usage values are reported as an invalid response instead of shown as zero.

## Troubleshooting

- **"No Z.ai API key"**: add a key in Settings → API Keys, or export `ZAI_API_KEY`.
- **"Z.ai API key invalid"**: the key was rejected (HTTP 401/403, or HTTP 200 with `{"code":401,"success":false}` in the response body). Regenerate it in the [Z.ai console](https://z.ai/manage-apikey/apikey-list).
- **"No active GLM Coding Plan"** (amber notice by the name): the key is valid, but the account has no GLM Coding Plan. Subscribe at [z.ai/subscribe](https://z.ai/subscribe). Usage appears once your plan is active.
- **Meters show "No usage data"**: you have a plan, but the quota endpoint returned no usable limits yet. Check your [plan](https://z.ai/manage-apikey/coding-plan/personal/my-plan).

When Weekly is Always Visible and exhausted, the dashboard replaces its bar with **Usage Exhausted** and a live countdown plus the reset date and time, and temporarily hides the other Always Visible bars until a refresh reports available usage. On Demand rows and saved settings are preserved; independent model pools affect only their own session bar. See [Dashboard](../dashboard.md) for details.

If this account is pinned and its login becomes unavailable, its menu-bar icon stays visible but faded, with no usage values, until a refresh confirms a usable login. See [Menu Bar](../menu-bar.md#login-unavailable).
