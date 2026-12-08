import Foundation

/// Failures the Antigravity provider surfaces to the user when running the `agy` CLI.
enum AntigravityError: Error, LocalizedError, Equatable {
    /// The `agy` executable was not found on `PATH` or in standard install directories.
    case cliNotFound
    /// `agy` reported that the user is not signed in.
    case notSignedIn
    /// `agy` reported that the saved sign-in has expired.
    case authExpired
    /// `agy` exited 0, but its output had no recognizable quota rows.
    case invalidOutput
    /// `agy` timed out, failed to launch, or exited non-zero due to a transient error.
    case unavailable

    var errorDescription: String? {
        switch self {
        case .cliNotFound:
            return "Antigravity CLI (`agy`) not found. Install `agy` and try again."
        case .notSignedIn:
            return "Antigravity is not signed in. Run `agy` to sign in and try again."
        case .authExpired:
            return "Antigravity sign-in expired. Run `agy` to sign in again."
        case .invalidOutput:
            return "Couldn't read Antigravity usage from `agy`. Try updating `agy` and refreshing."
        case .unavailable:
            return "Antigravity usage is temporarily unavailable. Try again shortly."
        }
    }
}
