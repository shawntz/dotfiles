import Darwin
import Foundation
import ShawnCore
import ShawnLLM

struct LLMStopCommand: BuiltinCommand {
    let name = "llm stop"
    let section = BuiltinSection.models
    let summary = "Stop a model and free its memory"
    let usage = "[alias] [--all] [--dry-run]"
    let details: String? = """
    Without an alias it stops the one model 'shawn llm serve' started, and --all stops every one of them. Both leave the \
    models you loaded yourself, in LM Studio for example. Naming a model stops it whoever started it. A model shared on \
    the tailnet stops being shared, and --all stops sharing every model 'shawn llm serve' shared.
    """
    let options = [
        OptionSpec("all", "Stop every model shawn started"),
        OptionSpec("dry-run", short: "n", "Show what would happen; stop nothing"),
    ]

    /// How long a server gets to end by itself.
    static let patience: TimeInterval = 10

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        let style = context.style
        guard parsed.positionals.count <= 1, !(parsed.has("all") && !parsed.positionals.isEmpty) else {
            context.fail("shawn \(name): takes one model or --all")
            return ExitCode.usage
        }
        let runtime = LLMRuntime(context: context)
        let running = await runtime.running()
        let dryRun = parsed.has("dry-run")
        let targets: [RunningModel]
        if let word = parsed.positionals.first {
            let alias = runtime.registry.model(word)?.alias ?? word
            targets = running.filter { $0.alias == alias || $0.model == word || $0.apiModel == word }
            if targets.isEmpty {
                let others = running.isEmpty ? "" : " (running: \(running.map(\.name).joined(separator: ", ")))"
                context.out.line(style.muted("· \(word) is not running, so there is nothing to stop\(others)"))
                // After a restart the tailnet still lists it.
                return await unshare([alias], all: false, runtime: runtime, dryRun: dryRun) ? ExitCode.ok : ExitCode.failure
            }
        } else if parsed.has("all") {
            targets = running.filter { $0.served != nil }
            let left = running.filter { $0.served == nil }
            if !left.isEmpty {
                context.out.line(style.muted("· leaving \(left.map(\.name).joined(separator: ", ")), which shawn did not start"))
            }
        } else {
            targets = running.filter { $0.served != nil }
            let names = running.map(\.name).joined(separator: ", ")
            if targets.count > 1 {
                context.fail("shawn \(name): \(targets.count) models are running: \(targets.map(\.name).joined(separator: ", ")). Name one, or use --all")
                return ExitCode.usage
            }
            if targets.isEmpty, !running.isEmpty {
                context.fail("shawn \(name): shawn did not start what is running (\(names)). To stop it anyway, name it")
                return ExitCode.usage
            }
        }
        guard !targets.isEmpty else {
            context.out.line(style.muted("· nothing to stop"))
            return await unshare([], all: parsed.has("all"), runtime: runtime, dryRun: dryRun) ? ExitCode.ok : ExitCode.failure
        }

        var failed = false
        var stopped: [String] = []
        for target in targets {
            if await stop(target, runtime: runtime, dryRun: dryRun) {
                if let alias = target.served?.alias ?? target.alias { stopped.append(alias) }
            } else {
                failed = true
            }
        }
        if await !turnOffServer(runtime: runtime, stopping: targets, dryRun: dryRun) { failed = true }
        if await !unshare(stopped, all: parsed.has("all"), runtime: runtime, dryRun: dryRun) { failed = true }
        return failed ? ExitCode.failure : ExitCode.ok
    }

    /// Stops sharing `aliases` on the tailnet, and with `all` every model `serve` shared. Says nothing when none of
    /// them is shared, or without Tailscale.
    private func unshare(_ aliases: [String], all: Bool, runtime: LLMRuntime, dryRun: Bool) async -> Bool {
        let context = runtime.context, style = context.style
        let tailnet = Tailnet(context: context)
        guard let status = await tailnet.status(), Tailnet.problem(status) == nil, let me = status.me else { return true }
        let handlers = await tailnet.handlers(on: me)
        let listed = Tailnet.list(in: handlers).map(\.alias)
        let names = (all ? Array(Set(aliases + listed)) : aliases)
            .filter { handlers[Tailnet.path($0)] != nil || listed.contains($0) }.sorted()
        let steps = Tailnet.unshareSteps(names, handlers: handlers)
        guard !steps.isEmpty else { return true }
        if dryRun {
            for step in steps {
                context.out.line(style.muted(LLMText.dryRun) + " would run \(tailnet.request(step)?.displayString ?? Shell.join(["tailscale"] + step))")
            }
            return true
        }
        if let problem = await tailnet.run(steps) {
            context.fail("shawn \(name): could not stop sharing \(names.joined(separator: ", ")) on your tailnet: \(problem)")
            return false
        }
        context.out.line(style.ok("✓") + " stopped sharing \(names.joined(separator: ", ")) on your tailnet")
        return true
    }

    private func stop(_ model: RunningModel, runtime: LLMRuntime, dryRun: Bool) async -> Bool {
        let context = runtime.context, style = context.style
        let freed = model.memory.map { ", which frees \(ByteText.short($0))" } ?? ""
        switch model.backend {
        case .mlx:
            guard let pid = model.pid else { return false }
            if dryRun {
                context.out.line(style.muted(LLMText.dryRun) + " would end PID \(pid) (\(model.name) on port \(model.port))\(freed)")
                return true
            }
            guard await Self.end(pid, processes: context.processes) else {
                context.fail("shawn \(name): \(model.name) (PID \(pid)) is still running")
                return false
            }
        case .lmstudio:
            let arguments = ["unload", model.apiModel]
            if dryRun {
                context.out.line(style.muted(LLMText.dryRun) + " would run \(Shell.join(["lms"] + arguments))\(freed)")
                return true
            }
            let result = await runtime.lmstudio.run(arguments, timeout: 60)
            guard result.succeeded else {
                context.fail("shawn \(name): LM Studio did not unload \(model.name): \(result.tail())")
                return false
            }
        case .exo:
            guard let instance = model.exoInstance else { return false }
            if dryRun {
                context.out.line(style.muted(LLMText.dryRun) + " would ask exo to unload \(model.name) (instance \(instance))")
                return true
            }
            if let problem = await ExoAPI(http: context.services.localHTTP).delete(instance: instance) {
                context.fail("shawn \(name): exo did not unload \(model.name): \(problem)")
                return false
            }
        }
        if let alias = model.served?.alias { try? runtime.record(nil, alias: alias, backend: model.backend) }
        context.out.line(style.ok("✓") + " stopped \(model.name) (\(model.backend.displayName))\(freed)")
        return true
    }

    /// Asks first, then insists.
    static func end(_ pid: Int32, processes: any ProcessInspecting) async -> Bool {
        _ = processes.signal(pid, SIGTERM)
        for (wait, signal) in [(patience, SIGKILL), (2, SIGKILL)] {
            let deadline = Date().addingTimeInterval(wait)
            while Date() < deadline {
                if !processes.isRunning(pid) { return true }
                try? await Task.sleep(nanoseconds: 100_000_000)
            }
            _ = processes.signal(pid, signal)
        }
        return !processes.isRunning(pid)
    }

    /// LM Studio's API server goes off again when shawn turned it on and nothing shawn started needs it.
    private func turnOffServer(runtime: LLMRuntime, stopping: [RunningModel], dryRun: Bool) async -> Bool {
        let context = runtime.context, style = context.style
        guard stopping.contains(where: { $0.backend == .lmstudio && $0.served?.startedServer == true }) else { return true }
        let stopped = Set(stopping.filter { $0.backend == .lmstudio }.map(\.apiModel))
        let stillNeeded = (await runtime.running()).contains { $0.backend == .lmstudio && !stopped.contains($0.apiModel) }
        guard !stillNeeded else { return true }
        if dryRun {
            context.out.line(style.muted(LLMText.dryRun) + " would run lms server stop")
            return true
        }
        let result = await runtime.lmstudio.run(["server", "stop"], timeout: 60)
        guard result.succeeded else {
            context.fail("shawn \(name): LM Studio did not stop its server: \(result.tail())")
            return false
        }
        context.out.line(style.ok("✓") + " turned LM Studio's server off")
        return true
    }
}

struct LLMStatusCommand: BuiltinCommand {
    let name = "llm status"
    let section = BuiltinSection.models
    let summary = "What is running, on which port, and how much memory it takes"
    let usage = ""
    let details: String? = """
    It also lists the models this Mac shares on the tailnet, and those the other Macs on it share. 'shawn llm use \
    <alias>' points the agents at one of those.
    """

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard parsed != nil else { return code }
        let style = context.style
        let runtime = LLMRuntime(context: context)
        let running = await runtime.running()
        if running.isEmpty {
            context.out.line(style.muted("No local model is running. Start one with 'shawn llm serve <alias>'."))
        } else {
            show(running, runtime: runtime)
        }
        await showTailnet(context: context)
        return ExitCode.ok
    }

    private func show(_ running: [RunningModel], runtime: LLMRuntime) {
        let context = runtime.context, style = context.style
        let now = context.services.clock.now()
        var table = TextTable(header: ["MODEL", "BACKEND", "PORT", "CONTEXT", "MEMORY", "STARTED"])
        for model in running {
            table.rows.append([
                model.name, model.backend.displayName, model.isReachable ? String(model.port) : "off",
                model.context.map(LLMText.tokens) ?? "?", model.memory.map(ByteText.short) ?? "?",
                (model.backend == .exo && model.isBusy ? "loading, " : "")
                    + (model.served.map { LLMText.duration(now.timeIntervalSince($0.startedAt)) + " ago" } ?? "not by shawn"),
            ])
        }
        for line in table.lines(paint: { row, column, text in row == nil ? style.muted(text) : (column == 0 ? style.accent(text) : text) }) {
            context.out.line(line)
        }
        context.out.line("")
        for model in running where model.isReachable {
            context.out.line(style.muted("\(model.name): \(model.baseURL), model \"\(model.apiModel)\""))
        }
        let studio = running.filter { $0.backend == .lmstudio }
        if studio.contains(where: { !$0.isReachable }) {
            context.out.line(style.muted("LM Studio's API server is off, so other programs cannot reach its models. 'shawn llm serve <alias>' turns it on."))
        }
        if running.contains(where: { $0.backend == .exo }) {
            context.out.line(style.muted("exo spreads its models over the Macs in the cluster. 'shawn llm cluster status' shows them."))
        }
        if studio.count > 1 {
            context.out.line(style.muted("LM Studio does not say how much memory each of several models takes, so those numbers are their file sizes."))
        }
        // exo's models live on several Macs, so they do not count against this one.
        if running.contains(where: { $0.backend != .exo }) {
            let total = running.compactMap(\.memory).reduce(0, +)
            context.out.line(style.muted("\(ByteText.short(total)) of the \(ByteText.short(runtime.machine.gpuLimitBytes)) the GPU can use"))
        }
    }

    /// What this Mac shares on the tailnet, and what the other Macs share. Nothing without Tailscale.
    private func showTailnet(context: CLIContext) async {
        let style = context.style
        let tailnet = Tailnet(context: context)
        guard let status = await tailnet.status(), Tailnet.problem(status) == nil, let me = status.me else { return }
        let mine = Tailnet.list(in: await tailnet.handlers(on: me))
        let offers = await tailnet.offers(from: status.otherMacs)
        guard !mine.isEmpty || !offers.isEmpty else { return }
        context.out.line("")
        context.out.line("On your tailnet")
        var table = TextTable(header: ["MODEL", "MAC", "CONTEXT", "ADDRESS"])
        let rows = mine.map { (me, $0) } + offers.flatMap { offer in offer.models.map { (offer.device, $0) } }
        for (mac, model) in rows {
            table.rows.append([model.alias, mac == me ? "this Mac" : mac.label, LLMText.tokens(model.context),
                               "http://\(mac.dnsName)\(Tailnet.path(model.alias))/v1"])
        }
        for line in table.lines(paint: { row, column, text in row == nil ? style.muted(text) : (column == 0 ? style.accent(text) : text) }) {
            context.out.line(line)
        }
        if !offers.isEmpty {
            context.out.line(style.muted("'shawn llm use <alias>' points the agents at a model on another Mac."))
        }
    }
}
