import Foundation

/// Shared Antigravity widget IDs and exact metric labels for `AntigravityProvider` and
/// `AntigravityUsageMapper`.
///
/// Antigravity merged its quota pools on 2026-05-19 into a shared Gemini pool (Session / Weekly)
/// and a non-Gemini pool (Claude / Claude Weekly). `geminiID` retains `antigravity.geminiPro` so
/// existing layout preferences carry over without migration.
enum AntigravityMetric {
    static let geminiID = "antigravity.geminiPro"
    static let geminiWeeklyID = "antigravity.geminiWeekly"
    static let claudeID = "antigravity.claude"
    static let claudeWeeklyID = "antigravity.claudeWeekly"

    static let sessionLabel = "Session"
    static let weeklyLabel = "Weekly"
    static let claudeLabel = "Claude"
    static let claudeWeeklyLabel = "Claude Weekly"
}
