import Darwin
import Foundation
import Runway

@main
struct RunwayCLI {
    static func main() async {
        do {
            let arguments = try CLIArguments.parse(Array(CommandLine.arguments.dropFirst()))
            if arguments.showHelp {
                print(help)
                return
            }

            let app = AppBundleLocator.locate()
            if arguments.showVersion {
                print(app.version.map { "runway \($0)" } ?? "runway (development build)")
                return
            }

            guard let defaults = UserDefaults(suiteName: app.bundleIdentifier) else {
                throw CLIError.appDefaultsUnavailable
            }
            RunwayLogging.applyLevel(from: defaults)

            if arguments.watch {
                guard TerminalScreen.isInteractiveTTY else {
                    throw CLIError.interactiveTerminalRequired
                }
                let colorMode = ColorMode.detect(noColorFlag: arguments.noColor, isTTY: true)
                let session = try await UsageReader(userDefaults: defaults).readDashboard(
                    providerID: arguments.providerID,
                    force: arguments.force,
                    deferRefresh: true
                )
                let tui = await MainActor.run {
                    WatchTUI(
                        initialSession: session,
                        colorMode: colorMode,
                        expandAll: arguments.showAll,
                        refreshOnStart: session.needsInitialRefresh,
                        initialForce: arguments.force
                    )
                }
                let exitCode = await tui.run()
                RunwayLogging.flushFileSink()
                if exitCode != 0 {
                    exit(exitCode)
                }
                return
            }

            let isTTY = TerminalScreen.isStdoutTTY
            if arguments.outputsJSON(isStdoutTTY: isTTY) {
                let result = try await UsageReader(userDefaults: defaults).read(
                    providerID: arguments.providerID,
                    force: arguments.force
                )
                FileHandle.standardOutput.write(result.data)
                FileHandle.standardOutput.write(Data("\n".utf8))
                if !result.warnings.isEmpty {
                    result.warnings.forEach { writeError("warning: \($0)") }
                    RunwayLogging.flushFileSink()
                    exit(4)
                }
                // File-log appends queue off-thread; drain before the one-shot process returns so a
                // failure investigated from the log actually has its lines.
                RunwayLogging.flushFileSink()
                return
            }

            let colorMode = ColorMode.detect(noColorFlag: arguments.noColor, isTTY: isTTY)
            let session = try await UsageReader(userDefaults: defaults).readDashboard(
                providerID: arguments.providerID,
                force: arguments.force,
                deferRefresh: true
            )
            let needsRefresh = await MainActor.run { session.needsInitialRefresh }
            if needsRefresh {
                let spinner = await MainActor.run {
                    let indicator = TerminalLoadingSpinner(
                        pendingTitles: session.pendingRefreshTitles,
                        cachedLatestRefreshAt: session.cachedLatestRefreshAt,
                        colorMode: colorMode
                    )
                    indicator.start()
                    return indicator
                }
                _ = await session.performInitialRefresh(force: arguments.force) { progress in
                    spinner.update(progress: progress)
                }
                await MainActor.run { spinner.stop() }
            }
            let view = await MainActor.run { session.buildView() }
            let size = TerminalScreen.currentSize()
            let rendered = DashboardRenderer.render(
                view,
                options: DashboardRenderOptions(
                    width: size.columns,
                    colorMode: colorMode,
                    expandAll: arguments.showAll
                )
            )
            let output = rendered.allLines.joined(separator: "\n") + "\n"
            FileHandle.standardOutput.write(Data(output.utf8))
            if !session.warnings.isEmpty {
                session.warnings.forEach { writeError("warning: \($0)") }
                RunwayLogging.flushFileSink()
                exit(4)
            }
            RunwayLogging.flushFileSink()
        } catch CLIError.usage(let message) {
            fail("\(message)\nRun 'runway --help' for usage.", code: 2)
        } catch CLIError.interactiveTerminalRequired {
            fail("--watch requires an interactive terminal (TTY).", code: 2)
        } catch CLIError.appDefaultsUnavailable {
            fail("Could not open the Runway settings domain.", code: 4)
        } catch UsageReaderError.unknownProvider(let providerID) {
            fail("Unknown provider: \(providerID)", code: 2)
        } catch {
            fail(error.localizedDescription, code: 4)
        }
    }

    private static func writeError(_ message: String) {
        FileHandle.standardError.write(Data("runway: \(message)\n".utf8))
    }

    private static func fail(_ message: String, code: Int32) -> Never {
        writeError(message)
        // Drain queued file-log appends: every CLI error path must leave its lines in the log.
        RunwayLogging.flushFileSink()
        exit(code)
    }

    private static let help = """
    Usage: runway [provider] [options]

    Read limits through Runway's shared five-minute cache. Renders a graphical dashboard
    in a terminal and prints /v1/limits JSON when piped or given --json.

    Options:
      -w, --watch   Launch interactive full-screen TUI (arrows, enter, i, r, q)
      -a, --all     Expand all cards to include On Demand spend, charts, and resets
      --json        Print /v1/limits JSON even in an interactive terminal
      --force       Refresh even when the shared cache is still fresh
      --no-color    Disable ANSI colors
      -v, --version
      -h, --help
    """
}
