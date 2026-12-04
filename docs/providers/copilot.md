# Copilot

Tracks your GitHub Copilot quota using a GitHub token that Copilot tooling already left on your machine. No login flow and no browser cookies.

## What it tracks

| Metric | Meaning |
|---|---|
| Credits | Share of your monthly AI-credit allotment used. On org-managed seats with no allotment, a plain count of your own credits used this cycle |
| Extra Usage | Premium interactions used beyond your included credits, once extra spend is enabled |
| AI Credits Used | Total AI credits your organization used this month, with included/additional breakdown |
| Additional Spend | Dollars your organization was billed beyond its included AI credits |
| Chat | Chat-message quota used |
| Completions | Code-completion quota used |

Runway adapts the card to the account instead of showing every Copilot metric as "No data":

- **Individual paid plans** show Credits and, when enabled, Extra Usage.
- **Individual free plans** show Chat and Completions.
- **Business and Enterprise seats** show AI Credits Used and Additional Spend, plus your own Credits count when the seat reports one.

Metrics GitHub does not expose for the current account type are hidden. The applicable usage rows are Always Visible. None of the organization metrics are pinned to the menu bar by default. Percentage meters show percent used and, when the response includes one, a countdown to the next reset. The plan name (Pro, Business, Free) shows in the provider's header.

Since June 2026 GitHub Copilot bills all plans by AI credits:

- **Paid plans** meter the credit pool, so you see Credits (and Extra Usage if you have turned on additional spend). Chat and completions are unlimited on paid plans, so those rows are hidden.
- **Free plans** have no credits. You see the fixed Chat and Completions quotas GitHub reports. Both rows stay available if a refresh omits one bucket. The omitted metric shows No data until GitHub reports it again.
- **Org-managed seats** (Copilot Business or Enterprise assigned by an organization or directly by an enterprise) return no per-seat percent quota. If the response's premium bucket carries a `credits_used` count, Runway shows it as **Credits**, a plain count, since there is no allotment to divide by. This is your own consumption and needs no special access. Runway also looks up usage at the seat's billing entity (its organization, or its enterprise when the seat is assigned there) and shows **AI Credits Used** and **Additional Spend**. Caveats:
  - The numbers are organization-wide or enterprise-wide, not your personal share. GitHub does not expose per-seat usage.
  - Reading an org's billing requires you to be an org owner or billing manager. Reading enterprise-wide billing requires enterprise billing access (an org owner in that enterprise is enough). Without that access you see a managed-account message instead of "No data" placeholders, plus your own Credits count when the response carries one.
  - When Copilot identifies the seat's organization, Runway checks its enterprise before accepting an empty organization report, because consolidated usage is billed at the enterprise level. If a proven enterprise association stays unreadable, or the seat is an Enterprise seat and the credential cannot see enterprise associations at all, Runway keeps the managed-account state. For a Business seat, when no enterprise claims the organization (or associations cannot be read), a readable empty organization report stands. At the start of a billing month the card shows zero credits used, not the managed-account message. An unrelated empty report is never attributed to the seat.
  - When Copilot returns an empty organization list, the seat is assigned by the enterprise rather than by an org. Runway lists enterprises the token can see (`read:enterprise`) and reads each enterprise's Copilot usage. If that listing is denied, it derives candidate enterprise slugs from `/user/orgs` (the org login and its hyphen prefix, so `nextbyte-ai` also tries `nextbyte`) and reads those enterprise usage reports. It does not query those orgs' own billing endpoints, so a 503 there cannot take the card down.
- AI Credits Used is a plain count, not a percentage. The API reports total, included, and additional usage, but not the organization's full pool, and Runway does not invent a denominator.

A dollar credit figure ("$12 of $15 used") is not shown. GitHub only exposes it through the logged-in web billing page, which requires browser cookies, and the Copilot provider does not read browser cookies. Editors like VS Code show the same credit percentage from this endpoint, not a dollar amount.

## Where credentials come from

Checked in this order (prompt-free files first, Keychain last):

1. Copilot editor token: `~/.config/github-copilot/apps.json` (older `hosts.json`), written by the VS Code, JetBrains, and Neovim Copilot plugins.
2. GitHub CLI config: `~/.config/gh/hosts.yml` (`oauth_token`), when `gh` stores its token in a file.
3. GitHub CLI Keychain item (service `gh:github.com`), when `gh` stores its token in the system keyring. Automatic refreshes never request its secret. After launch or a credential change, the card shows a neutral **Connect** action. Runway reuses that value in memory for the running session while the item's non-secret metadata is unchanged. Choose **Always Allow** to avoid a dialog on future manual reads.

The editor token is preferred for the Copilot quota endpoint. For organization and enterprise billing, Runway tries the GitHub CLI credential first when Copilot identifies the seat organization or explicitly lists none (an enterprise-direct seat), because it can carry the required permissions, then falls back to the editor token. An empty report stays provisional until both credentials have been tried, so a credential with consolidated enterprise access can still supply the totals. When the Copilot response omits organization lists entirely, Runway keeps membership discovery on the credential that produced the Copilot card, so another local GitHub account cannot be mixed in.

### Setup

If usage does not appear, authenticate with the GitHub CLI:

```bash
brew install gh   # if needed
gh auth login     # choose GitHub.com and follow the prompts
```

Using Copilot in a supported editor is enough on its own. The editor writes the token to `apps.json`.

## Troubleshooting

- **"Sign in to GitHub Copilot…"**: no token was found. Sign in to Copilot in your editor, or run `gh auth login`.
- **"GitHub login found in Keychain"** (neutral key glyph / **Connect** button): `gh` keeps its token in the system keyring and it has not been loaded this session. Connect, and choose **Always Allow** to avoid a dialog on future manual reads.
- **"Keychain access to the GitHub login was declined"**: a manual read was denied. Refresh and choose **Always Allow** when macOS asks.
- **"GitHub login couldn't be read"**: the login keychain is unavailable, most often locked. Unlock it and refresh.
- **"GitHub token invalid or expired"**: the token was rejected (401/403). Re-authenticate with `gh auth login`.
- **"Copilot usage request failed (HTTP 403). Try again later."**: GitHub rate-limited the request (`retry-after` or `x-ratelimit-remaining: 0`). This is temporary and your login is still valid.
- **"Managed by Your Organization"** or **"Managed by Your Enterprise"**: GitHub does not expose a per-seat percent quota for Business/Enterprise, and none of the local credentials could read the organization or enterprise billing. Your own Credits count still shows when the seat reports one. Organization reporting requires organization billing access. Enterprise reporting requires billing access on that enterprise (org owner is enough). Listing enterprises with GraphQL needs `read:enterprise` (`gh auth refresh -s read:enterprise`); without it Runway still tries enterprise slugs derived from your membership orgs. Some editor-plugin tokens cannot read billing at all.

## Under the hood

`GET https://api.github.com/copilot_internal/user` with the standard Copilot client headers (API version `2025-04-01`). The response reports each bucket as percent remaining. The meters show percent used.

For org-managed seats (identified by the token-based-billing placeholder in that response), Runway first uses the response's organization list to query `GET /organizations/{org}/settings/billing/ai_credit/usage?product=Copilot`. GitHub defaults that endpoint to the current year and month. If an associated organization returns 403, 404, or an empty report, Runway resolves all enterprises visible to the token through GitHub GraphQL, verifies which enterprise owns that seat organization, and queries the enterprise AI-credit endpoint filtered to that organization and Copilot. This lets an enterprise billing manager see consolidated totals even when they do not administer the seat organization. If Copilot returns an empty organization list, Runway lists the viewer's enterprises when the token has `read:enterprise`, and queries `GET /enterprises/{enterprise}/settings/billing/ai_credit/usage?product=Copilot` with no organization filter. If GraphQL listing is denied, it lists `/user/orgs`, guesses enterprise slugs from those logins, and queries the same enterprise usage endpoint. It never queries membership orgs' own billing endpoints on this path. Rate-limited and other retryable REST or GraphQL failures fail that refresh, so the card keeps its last-good numbers with the usual warning treatment. Only explicit access errors show the managed-account state. If the Copilot response omits organization lists entirely, Runway falls back to `GET /user/orgs`, but only positive Copilot usage (not an empty current or cached report) can identify the seat's organization. Other AI products are excluded at the API boundary and ignored by the mapper. An org or enterprise is remembered only after it reports Copilot usage.

If this account is pinned and its login becomes unavailable, its menu-bar icon stays visible but faded, with no usage values, until a refresh confirms a usable login. See [Menu Bar](../menu-bar.md#login-unavailable).
