# Menu Bar

Star your most important metrics into the menu bar strip.

## Right-clicking the icon

Right-click (or control-click) the menu bar icon for a menu with **Settings**, **Memory** (opens the [Memory Explorer](memory-explorer.md)), and **Quit**. Left-click opens the popover.

## Starring

Star a metric from any row's right-click menu, or from the star beside a metric in Customize.

- The app ships with a default set of stars (Antigravity Session and Weekly, Claude Session and Weekly, Codex Weekly, Cursor Models and Other Models, Copilot Credits, Muse Five-Hour Usage and Weekly Usage, OpenRouter Balance, Z.ai Session and Weekly) so the strip shows numbers right away. Each discovered Claude or Codex account card gets its family's default stars with its own values. A card discovered later receives them once and then keeps your changes. A provider's Reset restores its defaults, and Reset All restores the full set. Only providers that are on render in the strip, and a fresh install starts with just the providers detected on your Mac (see [Dashboard § First launch](dashboard.md#first-launch)).
- At most **2 stars per provider**. If an account or plan change makes a starred metric unavailable, Runway keeps the star for a future switch back, and the dormant star does not use one of the two slots. If a later switch makes more than two saved stars live at once, the strip renders the first two in Customize order without deleting the others.
- When a star is not allowed, the star button stays clickable. Clicking it shakes and shows the reason in a temporary pill at the bottom of Customize (for example, "Up to 2 stars per provider").

## Styles

Settings → Appearance → Icon Style:

- **Text**: provider icon plus values. Percentages round to the same whole number as the dashboard. Rate Limit Resets shows `1 reset` or a plural count like `2 resets`. Two starred metrics from the same provider stack as a labeled pair. Hover an account segment to see that card's current name.
- **Bars**: a compact glyph with the first four starred metrics that have a limit. Metrics without limits only appear in Text style.

## Login unavailable

A pinned account with an expired, invalid, missing, or unreadable login stays in the menu bar as a faded provider icon with no values, even when no usage has loaded. This also applies when a login failure leaves cached usage or local spend history available. Both Text and Bars styles restore the normal icon and values after a successful refresh. Open the dashboard for the login notice and recovery steps. Unpinned and disabled accounts stay hidden. Temporary network failures do not count as login failures and cannot clear an already-known login failure.

## Exhausted weekly usage

When an account has used all of its weekly allowance, its menu-bar segment becomes a faded provider icon with no values. In Bars style, its bars are replaced by the faded icon beside any remaining active bars. The icon and values return to normal after a refresh reports available usage. Your stars stay saved, and Weekly does not need to be starred or Always Visible for this to work.

Independent model pools (Antigravity and Codex Spark) fade the icon only when all currently rendered starred metrics belong to exhausted pools. Dormant pins and pins beyond the two-value display limit do not count as usable alternatives. Other usable starred pools keep their values. Open the dashboard for the exhaustion message and reset time.

## Hiding usage while screen sharing

Settings → General → Privacy → **Hide From Screen Share** (off by default). While your screen is shared or recorded (a Zoom, Meet, or Teams share, a screen recording, macOS Screen Sharing), the strip shows the Runway icon and wordmark instead of your numbers. When the capture ends, your starred metrics come back. Captures you start yourself count too.

Detection uses the system's own screen-capture signal, the one that lights the capture indicator in the menu bar. Runway checks it the instant it changes, and again every few seconds while the setting is on.

Normally:

![The menu bar strip showing usage values](assets/menu-bar-privacy-idle.png)

While the screen is shared or recorded:

![The menu bar strip concealed behind the Runway wordmark](assets/menu-bar-privacy-sharing.png)

## The notch

On MacBooks with a notch, a crowded menu bar can push the Runway item under the notch where you cannot see or click it. Runway watches for this and recovers:

1. **Move back into view.** The item's remembered position is rewritten so it lands just right of the notch. This is the normal outcome. The strip can hop visibly.
2. **Surrogate button.** If the move does not stick, a small round Runway button appears just below the menu bar next to the notch. Click it to open the dashboard, drag it anywhere, or right-click for Hide Until Relaunch.
3. Either way, the dashboard opens beside the notch, never centered under it.

Free up menu bar space (quit other menu bar apps, or use a menu bar manager) and everything returns to normal.

On macOS 27 and later this recovery is off. The system folds items that do not fit behind a chevron next to the notch.

## What the strip shows

The strip only renders real data. A starred metric with nothing fetched yet is skipped. A provider whose stars all lack data disappears, icon included, unless it needs a login or its shared weekly allowance is exhausted. In both cases, its faded icon stays visible without values. When nothing has data, the strip shows the app icon. Stars follow your Customize order: Always Visible metrics first, then On Demand ones. A metric can be starred whether it is Always Visible or On Demand.
