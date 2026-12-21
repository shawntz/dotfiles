import Foundation

struct LLMCommand: BuiltinCommand {
    let name = "llm"
    let section = BuiltinSection.models
    let summary = "Set up, download and serve local models, and point agents at them"
    let usage = "<command> [arguments]"
    let details: String? = """
    The models are in llm/models.yaml in the config, and this Mac's own are in ~/.config/shawn/llm.yaml. \
    From a fresh Mac: shawn llm setup, then shawn llm list to see the models and which fit, then shawn llm pull <alias>, \
    shawn llm serve <alias> and shawn llm use <alias>. \
    'shawn llm <command> --help' explains each command.
    """

    var nested: [any BuiltinCommand] { Self.commands }
    var subcommands: [(name: String, summary: String)] { Self.commands.map { (Self.word($0), $0.summary) } }

    static let commands: [any BuiltinCommand] = [
        LLMSetupCommand(), LLMDoctorCommand(), LLMListCommand(), LLMPullCommand(), LLMServeCommand(), LLMStopCommand(), LLMStatusCommand(), LLMUseCommand(), LLMBenchCommand(), LLMChatCommand(), LLMClusterCommand(),
    ]

    /// `serve` for `llm serve`.
    static func word(_ command: any BuiltinCommand) -> String {
        command.name.split(separator: " ").last.map(String.init) ?? command.name
    }

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        guard let first = arguments.first, !["-h", "--help", "help"].contains(first) else {
            if arguments.first == "help", arguments.count > 1, let command = Self.commands.first(where: { Self.word($0) == arguments[1] }) {
                HelpCommand.printUsage(of: command, context: context)
            } else {
                HelpCommand.printUsage(of: self, context: context)
            }
            return arguments.isEmpty ? ExitCode.usage : ExitCode.ok
        }
        guard let command = Self.commands.first(where: { Self.word($0) == first }) else {
            let words = Self.commands.map(Self.word)
            let hint = Suggest.closest(to: first, in: words).map { ". Did you mean '\($0)'?" } ?? ""
            context.fail("shawn llm: there is no '\(first)'\(hint) (commands: \(words.joined(separator: ", ")))")
            return ExitCode.usage
        }
        return await command.run(Array(arguments.dropFirst()), context: context)
    }
}
