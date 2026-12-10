import Foundation

struct CLIArguments: Equatable, Sendable {
    var providerID: String?
    var force = false
    var json = false
    var watch = false
    var showAll = false
    var noColor = false
    var showHelp = false
    var showVersion = false

    static func parse(_ arguments: [String]) throws -> CLIArguments {
        var parsed = CLIArguments()
        for argument in arguments {
            switch argument {
            case "--force": parsed.force = true
            case "--json": parsed.json = true
            case "-w", "--watch": parsed.watch = true
            case "-a", "--all": parsed.showAll = true
            case "--no-color": parsed.noColor = true
            case "-h", "--help": parsed.showHelp = true
            case "-v", "--version": parsed.showVersion = true
            default:
                if argument.hasPrefix("-") {
                    throw CLIError.usage("Unknown option: \(argument)")
                }
                guard parsed.providerID == nil else {
                    throw CLIError.usage("Only one provider can be requested at a time.")
                }
                parsed.providerID = argument.lowercased()
            }
        }
        if parsed.json && parsed.watch {
            throw CLIError.usage("--watch cannot be combined with --json.")
        }
        return parsed
    }

    /// True when output should be `/v1/limits` JSON rather than the graphical terminal view.
    func outputsJSON(isStdoutTTY: Bool) -> Bool {
        json || (!watch && !isStdoutTTY)
    }
}

enum CLIError: Error, Equatable {
    case usage(String)
    case appDefaultsUnavailable
    case interactiveTerminalRequired
}
