# OpenRouter

Tracks your [OpenRouter](https://openrouter.ai) credit balance and spend from your account API key.

## What it tracks

| Metric | Meaning |
|---|---|
| Balance | Prepaid credits remaining (account-wide) |
| Today | Spend so far today (account-wide across workspace keys for a Management key, or this key's own spend for a standard key) |
| This Week | Spend so far this week |
| This Month | Spend so far this month |
| Key Limit | Spend in the current limit window against this key's cap, with its UTC reset window when `limit_reset` is daily, weekly, or monthly. Shown only for standard keys that have a cap configured |

Runway shows the reported tier (such as "Pay as you go" or "Free tier") in the provider's header. Balance has no limit, so it does not trigger Almost Out alerts; only Key Limit can.

## Where credentials come from

OpenRouter has no companion app or CLI that leaves a credential on your machine, so you supply an API key. Create one at [openrouter.ai/keys](https://openrouter.ai/keys), then add it in **Settings → API Keys**: expand OpenRouter, paste the key, and Save. The key is stored at `~/.config/runway/openrouter.json` and picked up on the next refresh.

You can also provide the key directly. Checked in this order, first match wins:

1. **Config file:** `~/.config/runway/openrouter.json`, the file the Settings card writes:

   ```json
   { "apiKey": "sk-or-v1-..." }
   ```

   A plain-text file containing just the key, or `~/.config/openrouter/key.json`, also works.

2. **Environment variable:** set `OPENROUTER_API_KEY` in your shell profile (`~/.zshrc` or `~/.zprofile`). On launch the app reads your login shell's environment, so a key exported there is picked up even when the app is started from Finder or the Dock. When a key is found here, the API Keys card shows it as read-only ("From environment") with a checkbox to override it with a saved key.

A key saved through the app overrides an environment key, because the config file is checked first. Removing the saved key falls back to the environment key, or to none.

## Troubleshooting

- **"No OpenRouter API key"**: add the key in Settings → API Keys (or the config file or env var), then refresh.
- **"API key invalid"**: the key was rejected (401/403). Check or recreate it at openrouter.ai/keys.

## Under the hood

REST calls with a `Bearer` token against `https://openrouter.ai/api/v1`:

- `GET /credits`: account-wide `total_credits` and `total_usage`. Balance comes from `total_credits - total_usage`.
- `GET /key`: the tier, `is_management_key`, and (for standard keys) daily, weekly, and monthly spend plus an optional per-key cap (`limit` minus `limit_remaining`, with UTC reset windows for `daily`, `weekly` starting Monday, and `monthly`).
- `GET /keys?include_disabled=true&include_expired=true&offset=...`: for a Management key (`is_management_key: true`), paginated across up to 50 pages of 100 keys and summed for account-wide Today, This Week, and This Month spend (a management key cannot run inference, so its own `/key` spend is always `$0.00`). If any page fails, the failure is logged and the three period spend rows are omitted rather than publishing a partial sum.

The `/credits` and `/key` calls are independent, and the card renders whatever succeeded: if one fails, the other's metrics still show. OpenRouter restricts some endpoints to certain key types, so the key is reported as invalid only when both calls return 401 or 403.

A period spend of `$0.00` is shown as a measured zero (the API reports it directly) rather than "No data". Credit values can be up to about 60 seconds stale on OpenRouter's side.

If this account is pinned and its login becomes unavailable, its menu-bar icon stays visible but faded, with no usage values, until a refresh confirms a usable login. See [Menu Bar](../menu-bar.md#login-unavailable).
