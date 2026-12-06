import Foundation
import Runway

struct AppBundleLocator: Sendable {
    let bundleIdentifier: String
    let version: String?

    static func locate(
        executableURL: URL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0]),
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> AppBundleLocator {
        let info = ContainingAppBundle.url(for: executableURL)
            .flatMap { NSDictionary(contentsOf: $0.appendingPathComponent("Contents/Info.plist")) }
        let version = info?["CFBundleShortVersionString"] as? String

        if let suite = environment["RUNWAY_DEFAULTS_SUITE"], !suite.isEmpty {
            return AppBundleLocator(bundleIdentifier: suite, version: version)
        }

        if let bundleIdentifier = info?["CFBundleIdentifier"] as? String {
            return AppBundleLocator(bundleIdentifier: bundleIdentifier, version: version)
        }

        return AppBundleLocator(bundleIdentifier: "com.mattstallone.runway", version: version)
    }
}
