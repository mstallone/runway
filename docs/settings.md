# Settings

Settings opens in its own window, separate from the popover. Open it from the popover footer's **gear** menu, with ⌘, while the popover is showing, or by right-clicking the menu bar icon and choosing Settings. Opening Settings closes the popover. Close the window with the red close button, Esc, ⌘W, or ⌘Q. ⌘Q closes only the Settings window. Runway keeps running in the menu bar. Quit it from the popover's gear menu or the menu bar icon's right-click menu.

The window has four tabs: **General**, **Appearance**, **Notifications**, and **Advanced**. It remembers the tab you were on, its size, and its position. It only exists while it is open, so a closed Settings window uses no memory or CPU.

While Settings is open, Runway briefly appears in the Dock, the same as during an [update session](updates.md). That is what brings the window to the front for a menu-bar-only app. It leaves the Dock when you close the window.

## General

| Setting | Options | What it does |
|---|---|---|
| Launch at Login | on/off | Registers the app as a login item. The system's login-item registry is the source of truth. |
| Global Shortcut | record a shortcut | Toggles the popover from anywhere. Click the field and press a combo. The ⓧ clears it. |

### iCloud Sync

**Sync Across Macs** is on by default. Turn it off here to keep this Mac local-only. It shares normalized Runway history and each device's latest usage snapshot through the app's private CloudKit database, and combines machine-local tokens and spend across Macs signed into the same iCloud account. Settings shows the five-minute write cadence and each device's relative **Updated** time. It also reports unavailable iCloud, loading, write, and malformed-record states. See [iCloud Sync](icloud-sync.md).

### Privacy

| Setting | Options | What it does |
|---|---|---|
| Hide From Screen Share | On / Off | Off by default. On replaces the menu bar strip with the Runway icon and wordmark while your screen is shared or recorded, and restores your starred metrics when the capture ends. See [Menu bar](menu-bar.md#hiding-usage-while-screen-sharing). |

## Appearance

| Setting | Options | What it does |
|---|---|---|
| Icon Style | Text / Bars | How starred metrics render in the menu bar. See [Menu bar](menu-bar.md). |
| Theme | System / Light / Dark | Appearance override for the popover and the Settings window. |
| Time Format | Auto / 12-hour / 24-hour | How exact times read ("Resets today at 6:38 PM" vs "18:38"). Auto follows the system. |
| Increase Transparency | Off / On | Off by default. On makes the popover translucent so your desktop shows through, with frosted surfaces behind the numbers and footer controls. It pauses when the macOS **Reduce Transparency** or **Increase Contrast** accessibility setting is on, and a note says so. |

### Dashboard

| Setting | Options | What it does |
|---|---|---|
| Show Total Spend | on/off | Whether the cross-provider [Total Spend](dashboard.md#total-spend) card shows at the top of the dashboard. On by default. The card appears whenever at least one enabled provider tracks spend (Antigravity, Claude, Codex, Cursor, Grok, Muse, OpenCode, Sakana Fugu). |
| Total Spend Style | Pie / Bar / Table | How the Total Spend card draws its breakdown. Table shows providers down and periods across. Bar and Pie show period tiles over a share bar or a ring. Pie by default. Hidden while Show Total Spend is off. The same choice is in the **View** submenu of the card's header menu. See [Total Spend](dashboard.md#total-spend). |
| Group Accounts by Provider | Off / On | Off by default gives every account its own card. On puts all accounts of one provider (several Claude or Codex logins) in a single card under one provider header. See [Dashboard](dashboard.md). |

### Usage Display

| Setting | Options | What it does |
|---|---|---|
| Show Usage As | Used / Left | Whether bounded metrics read "48% used" or "52% left". |
| Reset Times | Countdown / Exact time | A countdown ("Resets in 3h 25m") vs the exact time ("Resets 6:38 PM"). |
| Always Show Pacing | Off / On | Off by default shows the even-pace tick only when a metric is close to or over its limit. On adds the even-pace tick to on-track limits with a reset window as well. Hovering any paced tile shows its projection ("~33% left"). Metrics without a reset window have no pace to show. A metric with nothing used yet stays plain. |

## Notifications

Runway can send a macOS notification when a metric runs low, its pace gets worse, a weekly or monthly limit is about to reset mostly unused, or an unused reset credit is about to expire. Alerts work while the app runs in the menu bar, even with the popover closed.

| Setting | Options | What it does |
|---|---|---|
| Almost Out | On / Off | Alerts when a metric crosses under 10% remaining, including limits without a reset window. |
| Cutting It Close | On / Off | Alerts when a metric is projected to finish the period close to its limit. |
| Burning Fast | On / Off | Alerts when a metric is projected to run out before it resets. |
| Use It or Lose It | On / Off | Alerts when a weekly or monthly limit has over 50% left within 24 hours of reset. Skips session/daily windows and dollar spending caps. |
| Reset Expiry Reminders | On / Off | Reminds you before unused Claude, Codex, Grok, and Z.ai resets expire: 48 hours, 24 hours, 2 hours, 1 hour, and 15 minutes. |

Pace alerts fire on a new crossing or when pace worsens, then stay quiet while that condition is unchanged. A quota already in a bad state (or already inside the last 24 hours with over 50% left) when Runway launches sets the baseline without alerting. If it recovers and later worsens again, the alert fires again. A new reset period also clears the reset-based history. **Almost Out** uses only the remaining share, so it also works for limits without a reset window. **Cutting It Close** and **Burning Fast** need a reset window. **Use It or Lose It** fires at most once per reset window for non-dollar limits longer than a day. Metrics whose data cannot be read never alert. Turn all five settings off to silence everything. Several alerts at once stack into one grouped banner.

All five default off. The first time you turn one on, Runway asks for notification permission. If you decline, or later turn notifications off for Runway in System Settings, a warning mark appears on the Notifications header and an "Open System Settings" button shows under the toggles that opens Runway's own page in System Settings → Notifications. Permission is checked for each delivery; re-enabling notifications does not require restarting Runway. A notification's title is the alert name, its subtitle names the provider and metric, and its body is the plain-language verdict. Tapping an alert opens the popover.

### Reset Expiry Reminders

These reminders cover unused reset credits on enabled providers, even if the Rate Limit Resets row is hidden in Customize. They do not remind about the normal session or weekly quota reset. Each provider card and expiry has its own reminder; credits expiring in the same second share a reminder showing their count. Expiry times must be known.

Runway schedules the next reminder or expiry directly and reschedules when data or settings change. It also rechecks after Mac wake or a clock change. No timer runs when reminders are off or there are no known expiries. After launch, new reminders wait for that provider's first successful refresh; cached data alone cannot trigger an alert. Each milestone replaces the previous notification for that reset. Dismissing it keeps it dismissed until the next milestone, including across app restarts. If you launch or wake after missing several milestones, only the most urgent one still relevant appears. No reminders are sent while Runway is quit or the Mac is asleep.

The current reminder is removed when the credit expires, a refresh no longer lists it, or you disable its provider or Reset Expiry Reminders. If a group's count changes, its outdated reminder is removed; the next milestone uses the new count. Temporarily missing expiry data also withdraws it without forgetting which milestones already fired. A reminder that becomes obsolete while awaiting permission is skipped. The notification shows the exact expiry using your Time Format setting at delivery. The countdown updates at the next milestone. Failed deliveries retry after five minutes, at an earlier milestone, or when data changes, and show a message in Notifications settings. If a replacement fails, the previous alert stays in place.

For notifications that stay onscreen until dismissed, choose **Alerts** for Runway in **System Settings → Notifications**. Runway requests that style by default, but macOS and your saved choice control it; the app cannot force persistent alerts. The shortcut under Reset Expiry Reminders opens Runway's page there directly.

## Advanced

### Command Line

| Setting | Options | What it does |
|---|---|---|
| Terminal Helper | Install / Uninstall | Adds a global `runway` command that agents can use to read limits. See [CLI](cli.md). |

### Logging

| Setting | Options | What it does |
|---|---|---|
| Log Level | Error / Warning / Info / Debug | How much detail the app writes to its log file. Defaults to Info and persists across launches. Raise to Debug while reproducing a problem. Applies immediately. |
| Copy Log Path | button | Copies the log file path (`~/Library/Logs/Runway/Runway.log`) to the clipboard. |
| Reveal in Finder | button | Opens a Finder window with the log file selected. |

See [Logging](logging.md) for subsystem tags, the file size cap, and what is never logged.

### Updates

The Updates section appears in official packaged builds that include the signed update feed. Local developer builds do not show it.

| Setting | Options | What it does |
|---|---|---|
| Update Automatically | On / Off | Whether Sparkle checks for updates in the background. You can still check manually when this is off. |
| Check for Updates… | button | Starts a manual update check and opens Sparkle's update window. |

See [Updates](updates.md).

## Version

The app version shows in the popover footer.

Your settings carry across updates: layout, stars, preferences, and the shortcut. When an update changes how a setting is stored, the app upgrades it in place on launch, stepping through any skipped versions. Nothing is reset.

Which providers you have on also carries across updates. A new install picks its starting set by detecting the AI tools on your Mac (see [Dashboard § First launch](dashboard.md#first-launch)). When an update ships a provider you have never seen, the same local detection runs once for that provider and turns it on only if you have the tool. See [Which Providers Are On](provider-enablement.md).
