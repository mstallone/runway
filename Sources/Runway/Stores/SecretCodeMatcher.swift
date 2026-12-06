import Foundation

/// One recognized key in the secret transparency code. A pure token so the matcher carries no AppKit
/// dependency and stays unit-testable by feeding tokens directly (the `NSEvent` → token mapping lives in
/// `TooMuchTransparencyKeyReader`, the event-source layer).
enum SecretCodeKey: Equatable, Sendable {
    case up, down, left, right, a, b
}

/// Matches the secret transparency sequence (↑ ↑ ↓ ↓ ← → ← → B A) using a sliding window of the
/// last `target.count` tokens, clearing its buffer on each match so re-entry toggles the mode off.
struct SecretCodeMatcher {
    /// The canonical secret code.
    static let sequence: [SecretCodeKey] = [.up, .up, .down, .down, .left, .right, .left, .right, .b, .a]

    private let target: [SecretCodeKey]
    private var buffer: [SecretCodeKey] = []

    init(target: [SecretCodeKey] = SecretCodeMatcher.sequence) {
        self.target = target
    }

    /// Feed one token. Returns `true` when this token completes the full sequence.
    mutating func accept(_ token: SecretCodeKey) -> Bool {
        buffer.append(token)
        if buffer.count > target.count {
            buffer.removeFirst(buffer.count - target.count)
        }
        guard buffer == target else { return false }
        buffer.removeAll(keepingCapacity: true)
        return true
    }

    /// Drop any partial progress (e.g. when a non-sequence key breaks the run).
    mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
    }
}
