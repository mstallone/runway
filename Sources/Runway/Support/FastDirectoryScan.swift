import Darwin
import Foundation

/// Low-overhead POSIX `opendir`/`readdir` directory lister that inspects `d_type` directly
/// (falling back to `stat` only for symlinks or `DT_UNKNOWN`) instead of per-entry Foundation
/// `URLResourceValues` metadata queries.
enum FastDirectoryScan {
    static func subdirectories(of url: URL) -> [URL] {
        let basePath = url.path
        guard let dir = opendir(basePath) else { return [] }
        defer { closedir(dir) }

        var results: [URL] = []
        while let entry = readdir(dir) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
                    String(cString: $0)
                }
            }
            if name == "." || name == ".." { continue }

            let dType = entry.pointee.d_type
            let isDir: Bool
            if dType == DT_DIR {
                isDir = true
            } else if dType == DT_UNKNOWN {
                let fullPath = basePath == "/" ? "/\(name)" : "\(basePath)/\(name)"
                var st = stat()
                // Match Foundation's `.isDirectoryKey`: symlinks to directories are not directories.
                isDir = lstat(fullPath, &st) == 0 && (st.st_mode & S_IFMT) == S_IFDIR
            } else {
                isDir = false
            }

            if isDir {
                results.append(url.appendingPathComponent(name, isDirectory: true))
            }
        }
        return results
    }
}
