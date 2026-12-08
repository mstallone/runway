import XCTest
@testable import Runway

final class AntigravityProviderTests: XCTestCase {

    // MARK: - Helpers

    private func makeEmptyScanner() -> AntigravityLogUsageScanner {
        AntigravityLogUsageScanner(
            rootsOverride: [FileManager.default.temporaryDirectory.appendingPathComponent("empty-agy-\(UUID().uuidString)")],
            incrementalScanner: IncrementalJSONLScanner(logTag: LogTag.plugin("antigravity-test"))
        )
    }

    private func used(_ line: MetricLine?) -> Double? {
        guard case .progress(_, let used, _, _, _, _, _)? = line else { return nil }
        return used
    }

    private func resetsAt(_ line: MetricLine?) -> Date? {
        guard case .progress(_, _, _, _, let resetsAt, _, _)? = line else { return nil }
        return resetsAt
    }

    private func periodMs(_ line: MetricLine?) -> Int? {
        guard case .progress(_, _, _, _, _, let periodMs, _)? = line else { return nil }
        return periodMs
    }

    private let sampleTSV = """
    Gemini Models\tWeekly Limit Remaining\t31%\t2026-12-08T06:52:23Z
    Gemini Models\tFive Hour Limit Remaining\t92%\t2026-12-04T11:37:18Z
    Claude and GPT models\tWeekly Limit Remaining\t100%\t1970-01-01T00:00:00Z
    Claude and GPT models\tFive Hour Limit Remaining\t100%\t1970-01-01T00:00:00Z
    """

    private let sampleTTY = """
    Quota:
    Gemini Models          Weekly Limit Remaining     31%   2026-12-07 22:52 PST
    Gemini Models          Five Hour Limit Remaining  92%   2026-12-04 03:37 PST
    Claude and GPT models  Weekly Limit Remaining     100%  1969-12-31 16:00 PST
    Claude and GPT models  Five Hour Limit Remaining  100%  1969-12-31 16:00 PST
    """

    // MARK: - Mapper: TSV & TTY output parsing

    func testParseTSVOutputProducesFourOrderedLinesWithEpochZeroCleared() throws {
        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(sampleTSV))

        // Canonical descriptor order: Session, Weekly, Claude, Claude Weekly (even though agy prints
        // Weekly before Five Hour).
        XCTAssertEqual(lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(lines.map { used($0) }, [8, 69, 0, 0])
        XCTAssertEqual(resetsAt(lines[0]), RunwayISO8601.date(from: "2026-12-04T11:37:18Z"))
        XCTAssertEqual(resetsAt(lines[1]), RunwayISO8601.date(from: "2026-12-08T06:52:23Z"))
        // Unix epoch zero (`1970-01-01T00:00:00Z`) represents an unstarted window -> nil resetsAt
        // and nil periodDurationMs so weekly meters don't display a static "Resets in 7d" label.
        XCTAssertNil(resetsAt(lines[2]))
        XCTAssertNil(resetsAt(lines[3]))
        XCTAssertEqual(lines.map { periodMs($0) }, [
            MetricPeriod.sessionMs, MetricPeriod.weekMs, nil, nil
        ])
    }

    @MainActor
    func testUntouchedWeeklyMeterOmitsCountdownWhileSessionReadsNotStarted() throws {
        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(sampleTSV))
        let descriptors = AntigravityProvider().widgetDescriptors
        let claudeSession = try XCTUnwrap(descriptors.first { $0.id == AntigravityMetric.claudeID })
        let claudeWeekly = try XCTUnwrap(descriptors.first { $0.id == AntigravityMetric.claudeWeeklyID })

        let sessionLine = try XCTUnwrap(lines.first { $0.label == AntigravityMetric.claudeLabel })
        let weeklyLine = try XCTUnwrap(lines.first { $0.label == AntigravityMetric.claudeWeeklyLabel })

        var sessionData = WidgetData(
            title: claudeSession.sample.title,
            icon: claudeSession.sample.icon,
            kind: .percent,
            used: used(sessionLine) ?? -1,
            limit: 100
        )
        sessionData.sessionStartSignal = claudeSession.sample.sessionStartSignal
        sessionData.resetsAt = resetsAt(sessionLine)
        sessionData.periodDurationMs = periodMs(sessionLine)
        XCTAssertEqual(sessionData.boundedTrailingText(), "Not started")

        var weeklyData = WidgetData(
            title: claudeWeekly.sample.title,
            icon: claudeWeekly.sample.icon,
            kind: .percent,
            used: used(weeklyLine) ?? -1,
            limit: 100
        )
        weeklyData.sessionStartSignal = claudeWeekly.sample.sessionStartSignal
        weeklyData.resetsAt = resetsAt(weeklyLine)
        weeklyData.periodDurationMs = periodMs(weeklyLine)
        XCTAssertNil(weeklyData.boundedTrailingText(), "untouched weekly meter must not show a bogus 'Resets in 7d' countdown")
    }

    func testParseTTYTableOutputMatchesExpectedMetricsAndClearsEpochZero() throws {
        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(sampleTTY))

        XCTAssertEqual(lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(lines.map { used($0) }, [8, 69, 0, 0])
        XCTAssertEqual(resetsAt(lines[0]), RunwayISO8601.date(from: "2026-12-04T11:37:00Z"))
        XCTAssertEqual(resetsAt(lines[1]), RunwayISO8601.date(from: "2026-12-08T06:52:00Z"))
        // 1969-12-31 16:00 PST == Unix epoch zero -> nil resetsAt & nil periodDurationMs.
        XCTAssertNil(resetsAt(lines[2]))
        XCTAssertNil(resetsAt(lines[3]))
        XCTAssertEqual(lines.map { periodMs($0) }, [MetricPeriod.sessionMs, MetricPeriod.weekMs, nil, nil])
    }

    func testParseTTYNumericTimezoneOffsetsAndSeconds() throws {
        let output = """
        Gemini Models          Weekly Limit Remaining     0%    2026-12-08 14:52 +08
        Gemini Models          Five Hour Limit Remaining  50%   2026-12-04 08:37:15 -0300
        Claude and GPT models  Weekly Limit Remaining     100%  N/A
        Claude and GPT models  Five Hour Limit Remaining  100%  none
        """
        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(output))

        XCTAssertEqual(lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(lines.map { used($0) }, [50, 100, 0, 0])
        XCTAssertEqual(resetsAt(lines[0]), RunwayISO8601.date(from: "2026-12-04T11:37:15Z"))
        XCTAssertEqual(resetsAt(lines[1]), RunwayISO8601.date(from: "2026-12-08T06:52:00Z"))
        XCTAssertNil(resetsAt(lines[2]))
        XCTAssertNil(resetsAt(lines[3]))
    }

    func testParseStripsANSIEscapeSequencesIncludingColonSGR() throws {
        let colored = "\u{001B}[1mQuota:\u{001B}[0m\n\u{001B}[38:5:196mGemini Models\u{001B}[0m\tFive Hour Limit Remaining\t75%\t2026-12-04T11:37:18Z\n"
        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(colored))

        XCTAssertEqual(lines.map(\.label), ["Session"])
        XCTAssertEqual(used(lines[0]), 25)
    }

    func testParseSupportsUsedWindowDirectionAndClamping() throws {
        let output = """
        Gemini Models\tFive Hour Limit Used\t120%\t2026-12-04T11:37:18Z
        Claude and GPT models\tWeekly Limit Remaining\t-10%\t-
        """
        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(output))

        XCTAssertEqual(lines.map(\.label), ["Session", "Claude Weekly"])
        XCTAssertEqual(used(lines[0]), 100)
        XCTAssertEqual(used(lines[1]), 100)
        XCTAssertNil(resetsAt(lines[1]))
    }

    func testParseSkipsUnknownPoolsAmbiguousWindowsEmptyCellsAndMalformedRows() throws {
        let output = """
        Gemini Image Models\tFive Hour Limit Remaining\t10%\t2026-12-04T11:37:18Z
        Claude and Gemini\tFive Hour Limit Remaining\t10%\t2026-12-04T11:37:18Z
        Garbage line without delimiter
        Gemini Models\tFive Hour Limit\t50%\t2026-12-04T11:37:18Z
        Gemini Models\tFive Hour Remaining Used\t50%\t2026-12-04T11:37:18Z
        Gemini Models\t\tFive Hour Limit Remaining\t50%
        Claude and GPT models\tFive Hour Limit Remaining\tnot-a-percent\t2026-12-04T11:37:18Z
        Gemini Models\tWeekly Limit Remaining\t40%\tnot-a-timestamp
        Claude and other models\tFive Hour Limit Remaining\t80%
        """
        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(output))

        XCTAssertEqual(lines.map(\.label), ["Weekly", "Claude"])
        XCTAssertEqual(used(lines[0]), 60)
        XCTAssertNil(resetsAt(lines[0]))
        XCTAssertEqual(used(lines[1]), 20)
        XCTAssertNil(resetsAt(lines[1]))
    }

    func testParseKeepsFirstRowOnDuplicateBuckets() throws {
        let output = """
        Gemini Models\tFive Hour Limit Remaining\t80%\t2026-12-04T11:37:18Z
        Gemini Models\tFive Hour Limit Remaining\t20%\t2026-12-04T12:00:00Z
        """
        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(output))

        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(used(lines[0]), 20)
        XCTAssertEqual(resetsAt(lines[0]), RunwayISO8601.date(from: "2026-12-04T11:37:18Z"))
    }

    func testParseReturnsNilWhenNoRecognizableQuotaRowsExist() {
        XCTAssertNil(AntigravityUsageMapper.parseUsageOutput(""))
        XCTAssertNil(AntigravityUsageMapper.parseUsageOutput("Quota:\n"))
        XCTAssertNil(AntigravityUsageMapper.parseUsageOutput("Error: something went wrong"))
    }

    @MainActor
    func testDescriptorLabelsMatchMapperBucketLabels() throws {
        let quotaDescriptorLabels = Set(
            AntigravityProvider().widgetDescriptors
                .filter { $0.sample.kind == .percent }
                .map(\.metricLabel)
        )
        XCTAssertEqual(Set(AntigravityUsageMapper.Bucket.allCases.map(\.label)), quotaDescriptorLabels)

        let parsedLabels = Set(try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(sampleTSV)).map(\.label))
        XCTAssertEqual(parsedLabels, quotaDescriptorLabels)
    }

    // MARK: - Executable resolution

    func testResolveExecutablePrefersProcessPathThenLoginShellThenFallbacksAndExpandsTilde() {
        let clientFromProcessPath = AntigravityUsageClient(
            processRunner: RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: "", stderr: ""))),
            processPath: { "/custom/bin:/usr/bin" },
            loginShellPath: {
                XCTFail("login shell PATH should not be consulted once process PATH resolves agy")
                return "/shell/bin"
            },
            fallbackDirectories: ["/fallback/bin"],
            isExecutableFile: { $0 == "/custom/bin/agy" || $0 == "/fallback/bin/agy" }
        )
        XCTAssertEqual(clientFromProcessPath.resolveExecutable(), "/custom/bin/agy")

        let clientFromLoginShell = AntigravityUsageClient(
            processRunner: RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: "", stderr: ""))),
            processPath: { "/usr/bin:/bin" },
            loginShellPath: { "/shell/bin:/usr/bin" },
            fallbackDirectories: ["/fallback/bin"],
            isExecutableFile: { $0 == "/shell/bin/agy" }
        )
        XCTAssertEqual(clientFromLoginShell.resolveExecutable(), "/shell/bin/agy")

        let expandedHome = NSString(string: "~/.local/bin").expandingTildeInPath
        let clientFromTildeFallback = AntigravityUsageClient(
            processRunner: RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: "", stderr: ""))),
            processPath: { "/usr/bin:/bin" },
            loginShellPath: { nil },
            fallbackDirectories: ["~/.local/bin"],
            isExecutableFile: { $0 == "\(expandedHome)/agy" }
        )
        XCTAssertEqual(clientFromTildeFallback.resolveExecutable(), "\(expandedHome)/agy")
    }

    func testResolveExecutableIgnoresRelativePathEntries() {
        let client = AntigravityUsageClient(
            processRunner: RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: "", stderr: ""))),
            processPath: { ".:./bin:relative/bin" },
            loginShellPath: { "./shell-bin" },
            fallbackDirectories: [],
            isExecutableFile: { _ in true }
        )
        XCTAssertNil(client.resolveExecutable())
    }

    func testResolveExecutableIgnoresDirectoryAndNonExecutableRegularFileNamedAgy() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("RunwayTests.agy-check.\(UUID().uuidString)", isDirectory: true)
        let dirCase = tempDir.appendingPathComponent("dir-case", isDirectory: true)
        let fileCase = tempDir.appendingPathComponent("file-case", isDirectory: true)
        try FileManager.default.createDirectory(at: dirCase.appendingPathComponent("agy", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: fileCase, withIntermediateDirectories: true)
        let nonExecFile = fileCase.appendingPathComponent("agy")
        try Data("#!/bin/sh\n".utf8).write(to: nonExecFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: nonExecFile.path)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let client = AntigravityUsageClient(
            processRunner: RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: "", stderr: ""))),
            processPath: { "\(dirCase.path):\(fileCase.path)" },
            loginShellPath: { nil },
            fallbackDirectories: []
        )
        XCTAssertNil(client.resolveExecutable())
    }

    // MARK: - Auth error classification

    func testClassifyAuthErrorHandlesPrecedenceANSIAndAvoidsFalsePositives() {
        // Expired wins when both expiry and sign-in instructions are present.
        XCTAssertEqual(
            AntigravityUsageClient.classifyAuthError(in: "Token expired. Please sign in again."),
            .authExpired
        )
        // ANSI-styled auth messages still classify.
        XCTAssertEqual(
            AntigravityUsageClient.classifyAuthError(in: "\u{001B}[31mNot \u{001B}[1mlogged in\u{001B}[0m"),
            .notSignedIn
        )
        XCTAssertEqual(
            AntigravityUsageClient.classifyAuthError(in: "\u{001B}[31mCredentials\u{001B}[0m expired"),
            .authExpired
        )
        // Unrelated text containing "log in" / "sign in" substrings must not mark the user logged out.
        for benign in [
            "See error log in /tmp/agy.log",
            "log info: upstream 503",
            "failed to load catalog in region us-west",
            "design info unavailable"
        ] {
            XCTAssertNil(AntigravityUsageClient.classifyAuthError(in: benign), benign)
        }
    }

    // MARK: - Provider integration

    @MainActor
    func testHasLocalCredentialsMatchesExecutableResolution() async {
        let present = AntigravityProvider(usageClient: AntigravityUsageClient(
            processRunner: RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: "", stderr: ""))),
            processPath: { "/opt/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { $0 == "/opt/bin/agy" }
        ))
        let missing = AntigravityProvider(usageClient: AntigravityUsageClient(
            processRunner: RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: "", stderr: ""))),
            processPath: { "/usr/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { _ in false }
        ))

        let presentDetected = await present.hasLocalCredentials()
        let missingDetected = await missing.hasLocalCredentials()
        XCTAssertTrue(presentDetected)
        XCTAssertFalse(missingDetected)
    }

    @MainActor
    func testRefreshInvokesAgyPrintUsageWithMergedPathAndMapsFourMeters() async {
        let runner = RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: sampleTSV, stderr: "")))
        let client = AntigravityUsageClient(
            processRunner: runner,
            processPath: { "/usr/bin:/bin" },
            loginShellPath: { "/Users/test/.local/bin:/opt/homebrew/bin" },
            fallbackDirectories: ["/usr/local/bin"],
            isExecutableFile: { $0 == "/Users/test/.local/bin/agy" }
        )
        let provider = AntigravityProvider(usageClient: client, logUsageScanner: makeEmptyScanner())

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorText)
        XCTAssertNil(snapshot.plan)
        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertEqual(runner.invocations.first?.executable, "/Users/test/.local/bin/agy")
        XCTAssertEqual(runner.invocations.first?.arguments, ["usage", "--json"])
        XCTAssertEqual(runner.invocations.first?.environment["NO_COLOR"], "1")
        XCTAssertEqual(runner.invocations.first?.environment["AGY_CLI_DISABLE_AUTO_UPDATE"], "true")
        XCTAssertEqual(
            runner.invocations.first?.environment["PATH"],
            "/Users/test/.local/bin:/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin"
        )
        XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(snapshot.lines.map { used($0) }, [8, 69, 0, 0])
    }

    func testParseStructuredJSONUsageMapsFourPoolsAndIgnoresExtraBuckets() throws {
        let json = """
        {
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {
                      "id": "gemini-weekly",
                      "window": "weekly",
                      "remaining_fraction": 0.4445,
                      "reset_time": "2026-12-12T21:51:37Z"
                    },
                    {
                      "id": "gemini-5h",
                      "window": "5h",
                      "remaining_fraction": 0.7561,
                      "reset_time": "2026-12-08T23:56:59Z"
                    },
                    {
                      "id": "gemini-argon-wtu-weekly",
                      "window": "weekly",
                      "remaining_fraction": 0.1,
                      "reset_time": "2026-12-15T00:00:00Z"
                    }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {
                      "id": "3p-weekly",
                      "window": "weekly",
                      "remaining_fraction": 1,
                      "reset_time": "1970-01-01T00:00:00Z"
                    },
                    {
                      "id": "3p-5h",
                      "window": "5h",
                      "remaining_fraction": 0.9,
                      "reset_time": "2026-12-09T01:00:00Z"
                    }
                  ]
                }
              ]
            }
          }
        }
        """

        let lines = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(json))
        XCTAssertEqual(lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(lines.map { used($0) }, [24, 56, 10, 0])
        // Epoch zero maps to nil reset and nil periodDurationMs.
        if case .progress(_, _, _, _, let reset, let periodMs, _) = lines[3] {
            XCTAssertNil(reset)
            XCTAssertNil(periodMs)
        } else {
            XCTFail("expected progress line")
        }
    }

    @MainActor
    func testRefreshFallsBackToLegacyPrintUsageWhenCLILacksUsageSubcommand() async {
        let runner = RecordingProcessRunner(results: [
            .success(ProcessResult(exitCode: 2, stdout: "", stderr: #"error: unexpected argument "usage" found"#)),
            .success(ProcessResult(exitCode: 0, stdout: sampleTSV, stderr: ""))
        ])
        let client = AntigravityUsageClient(
            processRunner: runner,
            processPath: { "/opt/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { $0 == "/opt/bin/agy" }
        )
        let provider = AntigravityProvider(usageClient: client, logUsageScanner: makeEmptyScanner())

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorText)
        XCTAssertEqual(runner.invocations.map(\.arguments), [["usage", "--json"], ["-p", "/usage"]])
        XCTAssertEqual(snapshot.lines.map(\.label), ["Session", "Weekly", "Claude", "Claude Weekly"])
        XCTAssertEqual(snapshot.lines.map { used($0) }, [8, 69, 0, 0])
    }

    func testParseJSONFallsBackToResponseTextAndGroupWindowWithoutID() throws {
        // When structured groups are absent, falls back to the embedded TSV `response` string.
        let responseOnly = """
        {
          "status": "SUCCESS",
          "response": "Gemini Models\\tFive Hour Limit Remaining\\t80%\\t2026-12-08T23:00:00Z\\n"
        }
        """
        let fromResponse = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(responseOnly))
        XCTAssertEqual(fromResponse.map(\.label), ["Session"])
        XCTAssertEqual(fromResponse.map { used($0) }, [20])

        // When a structured bucket omits `id`, falls back to group name + window.
        let noIDJSON = """
        {
          "command": {
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    { "window": "5h", "remaining_fraction": 0.6, "reset_time": "2026-12-08T23:00:00Z" }
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    { "window": "weekly", "remaining_fraction": 0.25, "reset_time": "2026-12-12T00:00:00Z" }
                  ]
                }
              ]
            }
          }
        }
        """
        let fromGroupWindow = try XCTUnwrap(AntigravityUsageMapper.parseUsageOutput(noIDJSON))
        XCTAssertEqual(fromGroupWindow.map(\.label), ["Session", "Claude Weekly"])
        XCTAssertEqual(fromGroupWindow.map { used($0) }, [40, 75])
    }

    @MainActor
    func testRefreshAuthErrorDoesNotFallBackAndFailingLegacyFallbackReportsError() async {
        // Non-zero `usage --json` exit with an auth error surfaces immediately without running `-p /usage`.
        let authRunner = RecordingProcessRunner(results: [
            .success(ProcessResult(exitCode: 1, stdout: "", stderr: "Please sign in to view account usage"))
        ])
        let authClient = AntigravityUsageClient(
            processRunner: authRunner,
            processPath: { "/opt/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { $0 == "/opt/bin/agy" }
        )
        let authSnapshot = await AntigravityProvider(usageClient: authClient, logUsageScanner: makeEmptyScanner()).refresh()
        XCTAssertEqual(authSnapshot.errorText, AntigravityError.notSignedIn.localizedDescription)
        XCTAssertEqual(authRunner.invocations.map(\.arguments), [["usage", "--json"]])

        // Unsupported `usage` subcommand falls back to `-p /usage`, and a failure there surfaces its error.
        let fallbackFailRunner = RecordingProcessRunner(results: [
            .success(ProcessResult(exitCode: 2, stdout: "", stderr: "unknown command: usage")),
            .success(ProcessResult(exitCode: 1, stdout: "", stderr: "Token expired. Please sign in again."))
        ])
        let fallbackFailClient = AntigravityUsageClient(
            processRunner: fallbackFailRunner,
            processPath: { "/opt/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { $0 == "/opt/bin/agy" }
        )
        let fallbackSnapshot = await AntigravityProvider(usageClient: fallbackFailClient, logUsageScanner: makeEmptyScanner()).refresh()
        XCTAssertEqual(fallbackSnapshot.errorText, AntigravityError.authExpired.localizedDescription)
        XCTAssertEqual(fallbackFailRunner.invocations.map(\.arguments), [["usage", "--json"], ["-p", "/usage"]])
    }

    @MainActor
    func testRefreshReportsCLIMissingWhenAgyNotFound() async {
        let runner = RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: sampleTSV, stderr: "")))
        let client = AntigravityUsageClient(
            processRunner: runner,
            processPath: { "/usr/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { _ in false }
        )
        let provider = AntigravityProvider(
            usageClient: client,
            logUsageScanner: makeEmptyScanner()
        )

        let snapshot = await provider.refresh()

        XCTAssertEqual(snapshot.errorText, AntigravityError.cliNotFound.localizedDescription)
        XCTAssertTrue(runner.invocations.isEmpty)
    }

    @MainActor
    func testRefreshAppendsLocalTokenUsageAndFeedsTotalSpend() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("agy-provider-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let logsDir = root.appendingPathComponent("conv-1/.system_generated/logs", isDirectory: true)
        try FileManager.default.createDirectory(at: logsDir, withIntermediateDirectories: true)
        let now = try XCTUnwrap(RunwayISO8601.date(from: "2026-12-04T20:00:00Z"))
        let transcript = """
        {"type":"PLANNER_RESPONSE","status":"DONE","model":"gemini-4-neon-high","input_tokens":10000,"cache_read_tokens":40000,"output_tokens":2000,"created_at":"2026-12-04T19:00:00Z"}
        """
        try transcript.write(to: logsDir.appendingPathComponent("transcript.jsonl"), atomically: true, encoding: .utf8)

        let runner = RecordingProcessRunner(result: .success(ProcessResult(exitCode: 0, stdout: sampleTSV, stderr: "")))
        let client = AntigravityUsageClient(
            processRunner: runner,
            processPath: { "/opt/bin" },
            loginShellPath: { nil },
            fallbackDirectories: [],
            isExecutableFile: { $0 == "/opt/bin/agy" }
        )
        let scanner = AntigravityLogUsageScanner(
            rootsOverride: [root],
            incrementalScanner: IncrementalJSONLScanner(logTag: LogTag.plugin("antigravity-test"))
        )
        let pricingDir = FileManager.default.temporaryDirectory.appendingPathComponent("agy-pricing-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: pricingDir) }
        let pricing = await ModelPricingStore(
            http: RoutingHTTPClient(handler: { _ in throw URLError(.notConnectedToInternet) }),
            cacheDirectory: pricingDir
        ).current()
        let provider = AntigravityProvider(
            usageClient: client,
            logUsageScanner: scanner,
            now: { now },
            pricing: { pricing }
        )

        let snapshot = await provider.refresh()

        XCTAssertNil(snapshot.errorText)
        XCTAssertNotNil(snapshot.usageHistory)
        XCTAssertTrue(snapshot.lines.contains { $0.label == "Today" })
        XCTAssertTrue(snapshot.lines.contains { $0.label == "Last 30 Days" })
        XCTAssertTrue(snapshot.lines.contains { $0.label == "Usage Trend" })

        let totalSpend = TotalSpendAggregator.total(
            for: .today,
            providers: [provider.provider],
            snapshots: [provider.provider.id: snapshot]
        )
        XCTAssertEqual(totalSpend.slices.count, 1)
        XCTAssertEqual(totalSpend.slices[0].tokenCount, 52_000, accuracy: 0.5)
        XCTAssertGreaterThan(totalSpend.slices[0].amountUSD, 0)
    }

    @MainActor
    func testRefreshClassifiesAuthAndTransientCLIFailures() async {
        func run(result: Result<ProcessResult, Error>) async -> ProviderSnapshot {
            let runner = RecordingProcessRunner(result: result)
            let client = AntigravityUsageClient(
                processRunner: runner,
                processPath: { "/opt/bin" },
                loginShellPath: { nil },
                fallbackDirectories: [],
                isExecutableFile: { $0 == "/opt/bin/agy" }
            )
            return await AntigravityProvider(usageClient: client, logUsageScanner: makeEmptyScanner()).refresh()
        }

        let notSignedInStderr = await run(result: .success(ProcessResult(exitCode: 1, stdout: "", stderr: "Error: not logged in. Run agy to sign in.")))
        XCTAssertEqual(notSignedInStderr.errorText, AntigravityError.notSignedIn.localizedDescription)

        let notSignedInStdout = await run(result: .success(ProcessResult(exitCode: 1, stdout: "Not authenticated. Please sign in.", stderr: "")))
        XCTAssertEqual(notSignedInStdout.errorText, AntigravityError.notSignedIn.localizedDescription)

        let expired = await run(result: .success(ProcessResult(exitCode: 1, stdout: "", stderr: "oauth2: token expired (invalid_grant)")))
        XCTAssertEqual(expired.errorText, AntigravityError.authExpired.localizedDescription)

        let transient = await run(result: .success(ProcessResult(exitCode: 1, stdout: "", stderr: "upstream 503; see log in /tmp/agy.log")))
        XCTAssertEqual(transient.errorText, AntigravityError.unavailable.localizedDescription)

        let timedOut = await run(result: .failure(ProcessRunnerError.timedOut(executable: "/opt/bin/agy", timeout: 20)))
        XCTAssertEqual(timedOut.errorText, AntigravityError.unavailable.localizedDescription)

        let invalid = await run(result: .success(ProcessResult(exitCode: 0, stdout: "unexpected output", stderr: "")))
        XCTAssertEqual(invalid.errorText, AntigravityError.invalidOutput.localizedDescription)

        let exitZeroStdoutAuth = await run(result: .success(ProcessResult(exitCode: 0, stdout: "Please sign in first.", stderr: "")))
        XCTAssertEqual(exitZeroStdoutAuth.errorText, AntigravityError.notSignedIn.localizedDescription)

        let exitZeroStderrAuth = await run(result: .success(ProcessResult(exitCode: 0, stdout: "", stderr: "Error: session expired")))
        XCTAssertEqual(exitZeroStderrAuth.errorText, AntigravityError.authExpired.localizedDescription)
    }
}

private final class RecordingProcessRunner: ProcessRunning, @unchecked Sendable {
    struct Invocation: Sendable {
        var executable: String
        var arguments: [String]
        var environment: [String: String]
        var timeout: TimeInterval
    }

    private let lock = NSLock()
    private let results: [Result<ProcessResult, Error>]
    private var _invocations: [Invocation] = []

    init(result: Result<ProcessResult, Error>) {
        self.results = [result]
    }

    init(results: [Result<ProcessResult, Error>]) {
        self.results = results
    }

    var invocations: [Invocation] {
        lock.lock()
        defer { lock.unlock() }
        return _invocations
    }

    func run(
        executable: String,
        arguments: [String],
        environment: [String: String],
        timeout: TimeInterval
    ) throws -> ProcessResult {
        lock.lock()
        let index = _invocations.count
        _invocations.append(Invocation(executable: executable, arguments: arguments, environment: environment, timeout: timeout))
        lock.unlock()
        let result = results[min(index, results.count - 1)]
        return try result.get()
    }
}
