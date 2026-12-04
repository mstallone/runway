# Local HTTP API

Runway exposes a read-only HTTP API on the loopback interface so other local apps can read the same usage data shown in the menu bar.

**Base URL:** `http://127.0.0.1:6736`

The server starts with the app. If the port is already in use, the app disables the API for that session and notes it in the log.

## Routes

### `GET /v1/limits`

Returns an envelope for all **enabled** providers. Providers and resources are keyed by stable IDs. Values are raw scalars with explicit units. Use this route for new integrations. It is the exact format the `runway` CLI prints.

### `GET /v1/limits/:id`

Returns the same envelope for every provider the ID names, including disabled providers. Matching is plain string comparison. An exact provider ID names that provider. A family ID (`claude`, `codex`) names every account card of that family. With one account, the family ID names that one card. The same request always names the same providers.

- **200 OK**: limits envelope with every matched provider that has data. An `errors` entry appears when a refresh failed. A matched provider with no data yet has no entry.
- **404 Not Found**: the ID names no known provider and no family.

### `GET /v1/usage`

Returns the older UI-oriented snapshots for all **enabled** providers, in your dashboard order. This route is deprecated but still supported. New consumers should use `/v1/limits`.

Both routes read the same rendered snapshots. With iCloud Sync on, both see the same iCloud-combined usage as the dashboard. `/v1/usage` returns the old UI shape, and `/v1/limits` projects the data into stable resource IDs and raw values.

- **200 OK**: JSON array (empty `[]` when the app has not fetched anything yet).

### `GET /v1/usage/:id`

Returns the latest snapshots for every provider the ID names (same matching as `/v1/limits/:id`). Works for disabled providers too.

- **200 OK**: JSON array, one snapshot per matched provider that has one (`[]` when none do yet).
- **404 Not Found**: the ID names no known provider and no family.

> **Breaking change:** this route used to return a single JSON object and `204` when the provider had no snapshot. It now always returns an array, so the shape is the same whether an ID names one provider or a whole family.

### Everything else

Methods other than `GET` and `OPTIONS` return **405**. Unknown routes return **404**. When the server is already handling its maximum of 16 concurrent connections, requests get **503**. Back off and retry.

## Limits response shape

```jsonc
{
  "schema": "runway.limits.v1",
  "generatedAt": "2026-07-13T01:40:00.000Z",
  "providers": {
    "codex": {
      "displayName": "Codex",
      "plan": "Pro 200",
      "fetchedAt": "2026-07-13T01:39:30.000Z",
      "expiresAt": "2026-07-13T01:44:30.000Z",
      "stale": false,
      "resources": {
        "session": {
          "kind": "consumption",
          "unit": "percent",
          "used": 42,
          "limit": 100,
          "remaining": 58,
          "utilization": 0.42,
          "resetsAt": "2026-07-13T06:00:00.000Z",
          "windowSeconds": 18000
        },
        "credits": {
          "kind": "balance",
          "unit": "credits",
          "available": 821
        }
      }
    }
  },
  "errors": []
}
```

`kind` is `consumption` (`used`) or `balance` (`available`). Bounded consumption also carries `limit`, `remaining`, and a 0 to 1 `utilization`. Reset, window, expiry-list, and `estimated` fields appear only when the provider supplies that meaning. A provider or resource with no current value is omitted, never reported as zero. `expiresAt` is `fetchedAt` plus the five-minute freshness interval used by the app and CLI. `stale` says whether that instant has passed. While Anthropic rate-limits Claude, the limits Runway keeps report the `fetchedAt` of their last real fetch, so `expiresAt` is in the past and `stale` is `true` until a fetch succeeds. Refresh failures appear in `errors` as `{"providerId":"…","message":"…"}` while a last-good snapshot remains available.

For bounded resources, `unit` follows the provider's live metric format. Claude `extraUsage` uses the lowercase ISO currency code (for example `eur` or `jpy`) on non-USD accounts and `usd` otherwise. Cursor `totalUsage` is `percent` on percentage-based plans, `requests` on request-based Enterprise plans, and `usd` when Cursor reports a dollar pool. Copilot `premiumCredits` is `percent` on paid plans and a `credits` count on org-managed seats that only report personal `credits_used`. OpenCode `session`, `weekly`, and `monthly` and Antigravity `geminiSession`, `geminiWeekly`, `nonGeminiSession`, and `nonGeminiWeekly` are `percent`. An untouched OpenCode `session` or Antigravity window omits `resetsAt` (and Antigravity also omits `windowSeconds` until a reset instant exists). The field appears with the reset instant once the first model call starts the window, even while `used` is still 0, because both report whole percentages.

### Public resources

| Provider | Resource keys |
| --- | --- |
| Claude | `session`, `weekly`, `sonnet`, `fable`, `extraUsage`, `rateLimitResets` |
| Codex | `session`, `weekly`, `spark`, `sparkWeekly`, `credits`, `creditValue`, `rateLimitResets` |
| Cursor | `totalUsage`, `autoUsage`, `apiUsage`, `grokBot`, `onDemand`, `requests`, `credits` |
| Antigravity | `geminiSession`, `geminiWeekly`, `nonGeminiSession`, `nonGeminiWeekly` |
| Copilot | `premiumCredits`, `extraUsage`, `orgCredits`, `orgSpend`, `chat`, `completions` |
| Devin | `daily`, `weekly`, `extraUsageBalance` |
| Fireworks | `monthlySpend` |
| Grok | `weekly`, `rateLimitResets` |
| Kimi | `session`, `weekly` |
| OpenCode | `session`, `weekly`, `monthly` |
| OpenRouter | `balance`, `keyLimit` |
| Sakana Fugu | `session`, `weekly` |
| Z.ai | `session`, `weekly`, `webSearches`, `rateLimitResets` |

Charts, colors, subtitles, formatted badges, layout state, and historical spend periods are not part of this contract. Codex's combined Credits UI row becomes two resources: `credits` and `creditValue`.

## Legacy usage response shape

```jsonc
{
  "providerId": "claude",
  "displayName": "Claude",
  "plan": "Team 5x",
  "lines": [
    {
      "type": "progress",
      "label": "Session",
      "used": 42.0,
      "limit": 100.0,
      "format": { "kind": "percent" },          // or "dollars", "currency" (+ "code", ISO 4217, e.g. "EUR"), or "count" (+ "suffix")
      "resetsAt": "2026-03-26T13:00:00.161Z",   // optional
      "periodDurationMs": 18000000,             // optional
      "color": null
    },
    {
      "type": "text",
      "label": "Today",
      "value": "$5.17 · 9.2M tokens",
      "color": null,
      "subtitle": null
    },
    {
      "type": "badge",
      "label": "Pay as you go",
      "text": "$25.00 cap",
      "color": "#22c55e",
      "subtitle": null
    },
    {
      "type": "barChart",
      "label": "Usage Trend",
      "points": [
        { "label": "Mar 25", "value": 1200000.0, "valueLabel": "1.2M tokens" },
        { "label": "Mar 26", "value": 2400000.0, "valueLabel": "2.4M tokens" }
      ],
      "note": "Estimated from local Claude logs at API rates.",
      "color": null
    }
  ],
  "fetchedAt": "2026-03-26T11:16:29.000Z"
}
```

Line types are `progress`, `text`, `badge`, and `barChart`. A `barChart` line carries a `points` array, one `{ label, value, valueLabel? }` per day, oldest first, plus an optional `note`. `value` is the day's token count, `valueLabel` its formatted readout, and `label` a localized month and day (for example "Mar 25"). `fetchedAt` is when the snapshot was last fetched successfully (ISO 8601).

This API does not include the model breakdown that appears when you hover a spend row. Spend rows serialize as `text` lines.

In both shapes, `displayName` is the card's current name, including any rename. Match on `providerId` (or the envelope key), never on the name.

## Errors

```json
{ "error": "provider_not_found" }
```

Codes: `provider_not_found`, `not_found`, `method_not_allowed`, `server_busy`.

## CORS and privacy

All responses include permissive CORS headers (`Access-Control-Allow-Origin: *`, methods `GET, OPTIONS`). `OPTIONS` requests return **204**.

The server listens only on `127.0.0.1`, so other machines on your network cannot reach it. Because the CORS header is permissive, a web page open in your browser can read your usage from this API while the app is running. The data is the same usage numbers shown in the menu bar. Credentials and tokens are never served. The header stays permissive so existing local integrations keep working.

## Caching behavior

The API serves whatever the app is showing. Only successful fetches replace data, so a failed refresh never blanks the API. See [Refreshing & caching](refreshing.md).
