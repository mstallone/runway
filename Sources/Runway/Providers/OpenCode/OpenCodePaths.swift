import Foundation

/// Where OpenCode keeps its local data on this machine, shared by the auth store (reads `auth.json`
/// and the databases' credentials) and the usage scanners (read the SQLite logs). Resolution mirrors
/// OpenCode itself: an explicit `OPENCODE_DATA_DIR` wins, then `$XDG_DATA_HOME/opencode`, then the default `~/.local/share/opencode`.
enum OpenCodePaths {
    static func dataDirectory(environment: EnvironmentReading, homeDirectory: URL) -> String {
        if let override = environment.value(for: "OPENCODE_DATA_DIR")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            return expandHome(override).trimmingTrailingSlashes
        }
        if let xdg = environment.value(for: "XDG_DATA_HOME")?
            .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            return expandHome(xdg).trimmingTrailingSlashes + "/opencode"
        }
        return homeDirectory.appendingPathComponent(".local/share/opencode").path
    }

    static func authFilePath(dataDirectory: String) -> String {
        dataDirectory.trimmingTrailingSlashes + "/auth.json"
    }

    /// All `opencode*.db` release-channel databases in `dataDirectory` (excluding `-wal`/`-shm`),
    /// with stable `opencode.db` ordered first so first-match lookups prefer stable.
    /// Returns `[]` when the directory does not exist; rethrows enumeration errors on existing dirs.
    static func databaseFiles(in dataDirectory: String) throws -> [String] {
        let dir = expandHome(dataDirectory)
        let names: [String]
        do {
            names = try FileManager.default.contentsOfDirectory(atPath: dir)
        } catch {
            guard FileManager.default.fileExists(atPath: dir) else { return [] }
            throw error
        }
        return names
            .filter { $0.hasPrefix("opencode") && $0.hasSuffix(".db") }
            .sorted { lhs, rhs in
                if (lhs == "opencode.db") != (rhs == "opencode.db") { return lhs == "opencode.db" }
                return lhs < rhs
            }
            .map { dir.trimmingTrailingSlashes + "/" + $0 }
    }
}
