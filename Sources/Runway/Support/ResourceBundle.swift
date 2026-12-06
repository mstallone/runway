import Foundation

extension Bundle {
    /// Bundle carrying Runway's copied resources (provider SVGs, pricing supplement and snapshots).
    /// Searches packaged `.app` resource locations before falling back to `Bundle.module` for
    /// `swift run` / `swift test` (SwiftPM's generated `Bundle.module` checks only the app root and
    /// compile-time build tree, which crashes in shipped `.app` bundles).
    static let runwayResources: Bundle = {
        let bundleName = "Runway_Runway.bundle"
        let containingAppResources = Bundle.main.executableURL
            .flatMap(ContainingAppBundle.url(for:))?
            .appendingPathComponent("Contents/Resources", isDirectory: true)
        let searchBases: [URL?] = [
            Bundle.main.resourceURL,                          // packaged .app: Contents/Resources
            Bundle.main.bundleURL,                            // bundle beside the app root
            containingAppResources,                          // bundled CLI: helper -> app Resources
            Bundle(for: ResourceBundleToken.self).resourceURL,
            Bundle(for: ResourceBundleToken.self).bundleURL
        ]
        for case let base? in searchBases {
            guard let bundle = Bundle(url: base.appendingPathComponent(bundleName)) else { continue }
            if isValidRunwayResourceBundle(bundle) {
                return bundle
            }
            // `Bundle(url:)` succeeds for any directory; validate sentinel contents before accepting.
            AppLog.warn(.config, "ignoring resource bundle at \(base.lastPathComponent): missing expected resources")
        }
        return .module
    }()
}

/// Sentinel check: a valid Runway resource bundle carries the bundled pricing supplement at its
/// root (`.copy("Resources/pricing_supplement.json")`). Uses the same lookup the pricing store relies
/// on, so it can never reject the real shipped bundle.
private func isValidRunwayResourceBundle(_ bundle: Bundle) -> Bool {
    bundle.url(forResource: "pricing_supplement", withExtension: "json") != nil
}

private final class ResourceBundleToken {}
