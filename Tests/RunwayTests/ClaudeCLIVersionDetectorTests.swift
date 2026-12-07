import Foundation
import XCTest
@testable import Runway

final class ClaudeCLIVersionDetectorTests: XCTestCase {
    func testFastPathExtractsNativeAndHomebrewVersionsWithoutRunningSubprocess() async {
        let runner = CountingProcessRunner(stdout: "9.9.9 (Claude Code)\n")
        let nativeDetector = ClaudeCLIVersionDetector(
            processRunner: runner,
            processPath: { "/fake/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { $0 == "/fake/bin/claude" },
            resolveSymlinks: { _ in "/Users/dev/.local/share/claude/versions/2.1.400" }
        )

        let nativeVersion = await nativeDetector.resolveVersion()
        XCTAssertEqual(nativeVersion, "2.1.400")
        XCTAssertEqual(runner.callCount, 0)

        let brewDetector = ClaudeCLIVersionDetector(
            processRunner: runner,
            processPath: { "/opt/homebrew/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { $0 == "/opt/homebrew/bin/claude" },
            resolveSymlinks: { _ in "/opt/homebrew/Caskroom/claude-code/2.1.410/claude" }
        )

        let brewVersion = await brewDetector.resolveVersion()
        XCTAssertEqual(brewVersion, "2.1.410")
        XCTAssertEqual(runner.callCount, 0)

        let brewLatestDetector = ClaudeCLIVersionDetector(
            processRunner: runner,
            processPath: { "/opt/homebrew/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { $0 == "/opt/homebrew/bin/claude" },
            resolveSymlinks: { _ in "/opt/homebrew/Caskroom/claude-code@latest/2.1.415/claude" }
        )

        let brewLatestVersion = await brewLatestDetector.resolveVersion()
        XCTAssertEqual(brewLatestVersion, "2.1.415")
        XCTAssertEqual(runner.callCount, 0)
    }

    func testSubprocessVersionIsCachedByBinaryFingerprintAndInvalidatesWhenModified() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("runway-claude-ver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let binary = tempDir.appendingPathComponent("claude")
        try "#!/bin/sh\necho 2.1.420\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let runner = CountingProcessRunner(stdout: "2.1.420 (Claude Code)\n")
        let clock = MutableClock(now: Date(timeIntervalSince1970: 1_780_000_000))
        let detector = ClaudeCLIVersionDetector(
            processRunner: runner,
            processPath: { tempDir.path },
            loginShellPath: { nil },
            fallbackDirectories: [],
            now: { clock.now }
        )

        let first = await detector.resolveVersion()
        let second = await detector.resolveVersion()
        XCTAssertEqual(first, "2.1.420")
        XCTAssertEqual(second, "2.1.420")
        XCTAssertEqual(runner.callCount, 1)

        // Updating the executable on disk changes its fingerprint and refreshes immediately.
        runner.stdout = "2.1.450 (Claude Code)\n"
        try "#!/bin/sh\necho 2.1.450 updated\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let updated = await detector.resolveVersion()
        XCTAssertEqual(updated, "2.1.450")
        XCTAssertEqual(runner.callCount, 2)

        // Advancing past cacheTTL also re-checks.
        runner.stdout = "2.1.460 (Claude Code)\n"
        clock.now = clock.now.addingTimeInterval(ClaudeCLIVersionDetector.cacheTTL + 1)
        let expired = await detector.resolveVersion()
        XCTAssertEqual(expired, "2.1.460")
        XCTAssertEqual(runner.callCount, 3)
    }

    func testFallbackFloorWinsOverOlderOrMissingOrMalformedCLI() async {
        let missingDetector = ClaudeCLIVersionDetector(
            processRunner: CountingProcessRunner(stdout: ""),
            processPath: { nil },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { _ in false }
        )
        let missingVersion = await missingDetector.resolveVersion()
        XCTAssertEqual(missingVersion, ClaudeCLIVersionDetector.fallbackVersion)

        XCTAssertEqual(
            ClaudeCLIVersionDetector.effectiveVersion(detected: "2.0.99", floor: "2.1.337"),
            "2.1.337"
        )
        XCTAssertEqual(
            ClaudeCLIVersionDetector.effectiveVersion(detected: "2.1.337-beta.1", floor: "2.1.337"),
            "2.1.337"
        )
        XCTAssertEqual(
            ClaudeCLIVersionDetector.effectiveVersion(detected: "2.1.338-beta.1", floor: "2.1.337"),
            "2.1.338-beta.1"
        )
        XCTAssertEqual(
            ClaudeCLIVersionDetector.effectiveVersion(detected: "2.2.0", floor: "2.1.337"),
            "2.2.0"
        )

        XCTAssertNil(ClaudeCLIVersionDetector.parseVersionOutput("not-a-version"))
        XCTAssertNil(ClaudeCLIVersionDetector.parseVersionToken("2.1.337\r\nX-Injected: 1"))
        XCTAssertNil(ClaudeCLIVersionDetector.parseVersionToken("٢.١.٣٣٧"))
    }

    func testFailedVersionCommandUsesShortRetryTTLInsteadOfFullCacheTTL() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("runway-claude-fail-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let binary = tempDir.appendingPathComponent("claude")
        try "#!/bin/sh\nexit 1\n".write(to: binary, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: binary.path)

        let runner = CountingProcessRunner(stdout: "")
        runner.exitCode = 1
        let clock = MutableClock(now: Date(timeIntervalSince1970: 1_780_000_000))
        let detector = ClaudeCLIVersionDetector(
            processRunner: runner,
            processPath: { tempDir.path },
            loginShellPath: { nil },
            fallbackDirectories: [],
            now: { clock.now }
        )

        let failed = await detector.resolveVersion()
        XCTAssertEqual(failed, ClaudeCLIVersionDetector.fallbackVersion)
        XCTAssertEqual(runner.callCount, 1)

        // Within failureCacheTTL, cached fallback is reused.
        clock.now = clock.now.addingTimeInterval(ClaudeCLIVersionDetector.failureCacheTTL - 10)
        _ = await detector.resolveVersion()
        XCTAssertEqual(runner.callCount, 1)

        // Past failureCacheTTL (well before cacheTTL), retries and picks up the recovered version.
        runner.exitCode = 0
        runner.stdout = "2.1.500 (Claude Code)\n"
        clock.now = clock.now.addingTimeInterval(20)
        let recovered = await detector.resolveVersion()
        XCTAssertEqual(recovered, "2.1.500")
        XCTAssertEqual(runner.callCount, 2)
    }
}

private final class CountingProcessRunner: ProcessRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _callCount = 0
    private var _stdout: String
    private var _exitCode: Int32 = 0

    init(stdout: String) {
        self._stdout = stdout
    }

    var callCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _callCount
    }

    var stdout: String {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _stdout
        }
        set {
            lock.lock()
            _stdout = newValue
            lock.unlock()
        }
    }

    var exitCode: Int32 {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _exitCode
        }
        set {
            lock.lock()
            _exitCode = newValue
            lock.unlock()
        }
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult {
        lock.lock()
        _callCount += 1
        let output = _stdout
        let code = _exitCode
        lock.unlock()
        return ProcessResult(exitCode: code, stdout: output, stderr: "")
    }
}

private final class MutableClock: @unchecked Sendable {
    private let lock = NSLock()
    private var _now: Date

    init(now: Date) {
        self._now = now
    }

    var now: Date {
        get {
            lock.lock()
            defer { lock.unlock() }
            return _now
        }
        set {
            lock.lock()
            _now = newValue
            lock.unlock()
        }
    }
}
