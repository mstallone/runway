import Foundation
import XCTest

final class ReleaseAppcastBootstrapTests: XCTestCase {
    func testNormalizerRenamesOnlyTheRSSChannelTitle() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let appcast = directory.appendingPathComponent("appcast.xml")
        let original = """
        <?xml version="1.0"?>
        <rss version="2.0">
            <channel>
                <title>OpenUsage</title>
                <item>
                    <title>0.8.1</title>
                    <enclosure url="https://example.com/OpenUsage-0.8.0.dmg"/>
                </item>
            </channel>
        </rss>
        """
        try original.write(to: appcast, atomically: true, encoding: .utf8)

        let script = repositoryRoot
            .appendingPathComponent("script/normalize_appcast_title.sh")
        let process = Process()
        let standardError = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, appcast.path, "Runway"]
        process.standardError = standardError

        try process.run()
        process.waitUntilExit()

        let error = standardError.fileHandleForReading.readDataToEndOfFile()
        XCTAssertEqual(process.terminationStatus, 0, String(decoding: error, as: UTF8.self))
        let updated = try String(contentsOf: appcast, encoding: .utf8)
        XCTAssertTrue(updated.contains("<title>Runway</title>"))
        XCTAssertTrue(updated.contains("<title>0.8.1</title>"))
        XCTAssertTrue(updated.contains("OpenUsage-0.8.0.dmg"))
        XCTAssertFalse(updated.contains("<title>OpenUsage</title>"))
    }

    func testNoReleasesStartsFresh() throws {
        XCTAssertEqual(try classify(existingTags: []), "fresh")
    }

    func testCurrentTagAsSoleReleaseAllowsFirstReleaseRetry() throws {
        XCTAssertEqual(try classify(existingTags: ["v0.8.0"]), "retry")
    }

    func testAnyPriorReleaseHistoryFailsClosed() throws {
        XCTAssertEqual(try classify(existingTags: ["v0.7.9"]), "history")
        XCTAssertEqual(
            try classify(existingTags: ["v0.8.0", "v0.7.9"]),
            "history"
        )
    }

    func testReleaseNotesExtractsCategorizedSummaryAndStopsBeforeCommitList() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let changelog = """
        # Changelog

        ## v0.9.0

        ### New Features
        - Add Sparkle notes

        ---

        ### Changelog
        - [abc1234] Raw commit line

        ## v0.8.9

        ### Bug Fixes
        - Older fix
        """
        try changelog.write(to: dir.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        let out = dir.appendingPathComponent("Runway-0.9.0.md")

        let result = try runReleaseNotes(heading: "v0.9.0", out: out, in: dir)
        XCTAssertEqual(result.status, 0, result.stderr)
        let extracted = try String(contentsOf: out, encoding: .utf8)
        XCTAssertTrue(extracted.contains("### New Features"))
        XCTAssertTrue(extracted.contains("- Add Sparkle notes"))
        XCTAssertFalse(extracted.contains("Raw commit line"))
        XCTAssertFalse(extracted.contains("Older fix"))
    }

    func testReleaseNotesStopsAtNextVersionWhenNoSeparatorPresent() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let changelog = """
        # Changelog

        ## v0.9.0

        ### Bug Fixes
        - Single fix

        ## v0.8.9

        ### Bug Fixes
        - Previous release
        """
        try changelog.write(to: dir.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)
        let out = dir.appendingPathComponent("Runway-0.9.0.md")

        let result = try runReleaseNotes(heading: "v0.9.0", out: out, in: dir)
        XCTAssertEqual(result.status, 0, result.stderr)
        let extracted = try String(contentsOf: out, encoding: .utf8)
        XCTAssertTrue(extracted.contains("- Single fix"))
        XCTAssertFalse(extracted.contains("Previous release"))
    }

    func testReleaseNotesFailsOnMissingOrEmptySection() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let changelog = """
        # Changelog

        ## v0.9.0

        ---

        ### Changelog
        - [abc1234] Raw commit
        """
        try changelog.write(to: dir.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)

        let missing = try runReleaseNotes(heading: "v9.9.9", out: dir.appendingPathComponent("missing.md"), in: dir)
        XCTAssertEqual(missing.status, 1, missing.stderr)
        XCTAssertTrue(missing.stderr.contains("has no \"## v9.9.9\" section"), missing.stderr)

        let empty = try runReleaseNotes(heading: "v0.9.0", out: dir.appendingPathComponent("empty.md"), in: dir)
        XCTAssertEqual(empty.status, 1, empty.stderr)
        XCTAssertTrue(empty.stderr.contains("section is empty"), empty.stderr)
    }

    func testReleaseNotesMatchesHeadingExactlyWithoutPrefixCollision() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let changelog = """
        # Changelog

        ## v0.9.10

        ### Bug Fixes
        - Ten

        ## v0.9.1

        ### Bug Fixes
        - One
        """
        try changelog.write(to: dir.appendingPathComponent("CHANGELOG.md"), atomically: true, encoding: .utf8)

        let out = dir.appendingPathComponent("Runway-0.9.1.md")
        let exact = try runReleaseNotes(heading: "v0.9.1", out: out, in: dir)
        XCTAssertEqual(exact.status, 0, exact.stderr)
        let extracted = try String(contentsOf: out, encoding: .utf8)
        XCTAssertTrue(extracted.contains("- One"))
        XCTAssertFalse(extracted.contains("- Ten"))

        let prefixOnly = try runReleaseNotes(heading: "v0.9", out: dir.appendingPathComponent("prefix.md"), in: dir)
        XCTAssertEqual(prefixOnly.status, 1, prefixOnly.stderr)
        XCTAssertTrue(prefixOnly.stderr.contains("has no \"## v0.9\" section"), prefixOnly.stderr)
    }

    private func makeTempDir() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func runReleaseNotes(heading: String, out: URL, in directory: URL) throws -> (status: Int32, stderr: String) {
        let script = repositoryRoot.appendingPathComponent("script/release_notes.sh")
        let process = Process()
        let stderr = Pipe()
        process.currentDirectoryURL = directory
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, heading, out.path]
        process.standardError = stderr
        try process.run()
        process.waitUntilExit()
        let errText = String(decoding: stderr.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        return (process.terminationStatus, errText)
    }

    private func classify(
        existingTags: [String],
        currentTag: String = "v0.8.0"
    ) throws -> String {
        let script = repositoryRoot
            .appendingPathComponent("script/classify_appcast_bootstrap.sh")

        let standardInput = Pipe()
        let standardOutput = Pipe()
        let standardError = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, currentTag]
        process.standardInput = standardInput
        process.standardOutput = standardOutput
        process.standardError = standardError

        try process.run()
        let input = existingTags.joined(separator: "\n") + (existingTags.isEmpty ? "" : "\n")
        standardInput.fileHandleForWriting.write(Data(input.utf8))
        try standardInput.fileHandleForWriting.close()
        process.waitUntilExit()

        let output = standardOutput.fileHandleForReading.readDataToEndOfFile()
        let error = standardError.fileHandleForReading.readDataToEndOfFile()
        XCTAssertEqual(
            process.terminationStatus,
            0,
            String(decoding: error, as: UTF8.self)
        )
        return String(decoding: output, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
