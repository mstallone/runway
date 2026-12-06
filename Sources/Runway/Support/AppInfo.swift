import Foundation

/// App version from `CFBundleShortVersionString`, falling back to `"dev"` for unbundled runs.
enum AppInfo {
    static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "dev"
    }
}
