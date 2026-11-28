import ShawnCore
import ShawnFun
import ShawnSync

struct GitHubCommand: BuiltinCommand {
    let name = "github"
    let section = BuiltinSection.setup
    let summary = "Sign in to GitHub and register the configured SSH keys"
    let usage = "auth [--force] [--dry-run]"
    let subcommands = [(name: "auth", summary: "Run the installer’s GitHub sign-in and key setup")]
    let options = [
        OptionSpec("force", "Start a new browser sign-in even if the saved login works"),
        OptionSpec("dry-run", short: "n", "Show what would happen; change nothing"),
    ]

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        guard parsed.positionals == ["auth"] else {
            context.fail("usage: shawn github \(usage)")
            return ExitCode.usage
        }

        let resolved: ResolvedConfig
        switch PlanLoader.local(context: context) {
        case .success(let config): resolved = config
        case .failure(let error):
            context.fail("shawn github auth: \(error)")
            return ExitCode.failure
        }

        let plan = resolved.plan
        var selection = Selection.defaults(for: plan)
        for item in plan.allItems where item.config.kind != "github" {
            selection.setItem(item, enabled: false)
        }
        for step in plan.steps where !step.items.contains(where: selection.isEnabled(item:)) {
            selection.setStep(step.id, enabled: false)
        }
        guard !selection.enabledItems(in: plan).isEmpty else {
            context.fail("shawn github auth: no enabled github item in the local config")
            return ExitCode.failure
        }

        let dryRun = parsed.has("dry-run")
        let interactive = context.terminal.stdinIsTTY || context.terminal.stderrIsTTY
        let interaction = context.interaction(TerminalInteraction.Options(allowPrompts: interactive && !dryRun))
        let engine = InstallEngine(plan: plan, environment: context.environment,
                                   options: RunOptions(dryRun: dryRun, reauthenticateGitHub: parsed.has("force")),
                                   interaction: interaction)
        let desktop: (any DesktopActions)? = interactive && !context.environment.isSandbox && !dryRun
            ? context.services.desktop : nil
        let renderer = InstallRenderer(plan: plan, selection: selection, fun: FunConfig.load(from: resolved.config).fun,
                                       terminal: context.terminal, out: context.out, desktop: desktop)
        let summary = await InstallCommand.run(engine: engine, selection: selection, renderer: renderer,
                                               catchInterrupts: interactive, context: context)
        if summary.wasCancelled { return ExitCode.interrupted }
        return summary.failures.isEmpty && summary.needsAttention == 0 ? ExitCode.ok : ExitCode.failure
    }
}
