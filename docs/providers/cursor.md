# Cursor

Tracks your Cursor plan usage using the login from the Cursor app.

## What it tracks

| Metric | Meaning |
|---|---|
| Credits | Credit balance left from grants and prepaid account balance (or `GetComplatCreditBalance` on unified accounts) |
| Total Usage | Plan usage for the billing cycle (percent or dollars; included request count vs. cap on request-based Enterprise accounts) |
| Requests | Optional copy of the included request count vs. cap for custom layouts |
| Cursor Models | Cursor-native model usage percent (Grok, Composer); omitted on unified accounts |
| Other Models | Third-party model usage percent; omitted on unified accounts |
| Grok Bot | Grok Bot weekly usage percent and reset countdown. Enabled by default, in the expanded section |
| Extra Usage | On-demand spend from the same budget as the limit: personal when Cursor returns a personal cap (including $0), otherwise the team pool. Without a limit, the first reported spend. Shown as a meter when Cursor returns a limit. Seats with no personal cap that spend from the team's shared pool see this row titled **Team Spend**. On unified accounts this comes from `usage-status?scope=user`, and is hidden when extra usage is off or unavailable, the limit is $0, or there is no limit and nothing spent |

Team seats that report both model-pool percentages, with at least one above zero, use those percentages instead of the legacy included-dollar cap. Total Usage shows Cursor's own total percentage when Cursor sends one, and has no data when Cursor sends only the two pools. Enterprise and Team seats that report a total percentage without a dollar limit stay on the primary path using that percentage; the REST fallback is used only when neither a dollar limit nor a total percentage is present. Team accounts without usable pool data keep the dollar meter, including accounts that return two zero pools.

When Cursor reports your plan name, Runway shows it in the provider's header. For organization seats where `GetPlanInfo` still returns a generic `"Pro"` name, the local or `usage-summary` org membership (`Enterprise` or `Team`) replaces it.

Grok Bot has its own weekly allowance, separate from Cursor's billing-cycle meter. It uses the existing Cursor login. Signing into the Grok CLI is not required. Accounts without a personal included allowance (including pooled enterprise seats) hide the meter.

## Where credentials come from

Be signed into the Cursor app. Runway reads Cursor's local state database and its keychain entries for the session tokens. Cursor credentials are read-only to Runway. It never refreshes a token and never writes the state database or keychain. The Cursor app owns the login. When the token lapses, the card shows **"Cursor login needs renewal"**. Sign in again where that login lives (open the Cursor app, or run `agent login` if you use the Cursor CLI), then refresh Runway.

Automatic refreshes never request the keychain secrets. After launch or a credential change, the card shows a neutral **Connect** action. That manual read is cached in memory for the running session while the items' non-secret metadata is unchanged. Choose **Always Allow** to avoid a dialog on future manual reads. If the login keychain cannot be inspected (it is locked, say), the card asks you to unlock it.

## The spend tiles

Today, Yesterday, Last 30 Days, and Usage Trend come from Cursor's usage export. Last 30 Days and Usage Trend include only today and the previous 30 local dates, even if the export contains extra rows. Runway uses the exported token counts and the shared model pricing to estimate cost locally. Cursor's export can arrive late, so the newest figures can lag current activity. Runway leaves malformed rows out instead of counting them as zero. A failed download, an export that takes longer than 60 seconds, invalid export schema, or broken CSV leaves spend history unavailable for that refresh. Live plan usage still updates. Each failure is recorded in the log without the exported usage data. Cursor's pricing table does not list the Grok Bot rows, so Runway prices default mode at Grok 4.6 Fast rates and automation and computer-use modes at Grok 4.6 rates.

## Troubleshooting

- **"Not logged in" / token errors**: open Cursor and make sure you are signed in, then refresh.
- **"Cursor's local login data couldn't be read"**: Cursor's state database exists but the read failed, usually because Cursor had it locked. Refresh again; restart Cursor if it persists. The cause is in the log.
- **Some metrics missing**: Cursor omits fields depending on plan type. Missing metrics show "No data".
- **Optional lookup failed**: plan, credit-grant, prepaid-balance, unified credit-balance (`GetComplatCreditBalance`), unified usage-status (`usage-status`), Grok Bot, and request-fallback failures are nonfatal when primary usage is available. Runway records fixed, credential-free reasons in the log.

## Under the hood

Connect RPC on `api2.cursor.sh` (dashboard usage, `DashboardService/GetComplatCreditBalance` on unified accounts, and `DashboardService/GetSandUsageStatus` for Grok Bot), `cursor.com/api/dashboard/v2/usage-status?scope=user` for unified-account extra usage, a combined REST fallback at `cursor.com/api/usage` and `cursor.com/api/usage-summary` for Enterprise and team accounts when primary usage has neither a dollar limit nor a total percentage, Stripe balance at `cursor.com/api/auth/stripe`, and the usage-events CSV export at `cursor.com/api/dashboard/export-usage-events-csv`. For organization and team-shaped seats on the primary RPC path, Runway also queries `cursor.com/api/usage-summary` when Extra Usage or org membership is missing there, merging Extra Usage and resolving the Enterprise/Team badge without replacing live pool meters. The fallback combines the included request allowance with structured percentages and user-scoped on-demand spend. Neither REST response is treated as the whole account snapshot by itself. All requests are read-only against the stored token. A 401/403 shows the renewal notice instead of refreshing and retrying. Optional endpoint failures are nonfatal when the other fallback response is usable and are recorded in the log. Per-day spend uses exported token counts priced through the shared [model pricing](../pricing.md). Cursor-native models (`auto`, `composer-*`) come from its supplement layer, which maintainers sync from [Cursor models & pricing](https://cursor.com/docs/models-and-pricing.md).

If this account is pinned and its login becomes unavailable, its menu-bar icon stays visible but faded, with no usage values, until a refresh confirms a usable login. See [Menu Bar](../menu-bar.md#login-unavailable).
