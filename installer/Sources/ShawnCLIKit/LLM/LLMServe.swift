import Darwin
import Foundation
import ShawnCore
import ShawnLLM

struct LLMServeCommand: BuiltinCommand {
    let name = "llm serve"
    let section = BuiltinSection.models
    let summary = "Start a model and wait until it answers"
    let usage = "<alias> [--backend mlx|lmstudio] [--ctx N] [--port N] [--local] [--force] [--dry-run]"
    let details: String? = """
    Loads the model with the registry's context length, lowered to the model's own maximum and to what fits in this \
    Mac's memory, then waits for a one-token reply. It refuses when another backend already has the same model loaded, \
    because the second copy takes as much memory again. LM Studio gets the context length when it loads the model. \
    mlx_lm.server has no such setting, so for it the number is what 'shawn llm' reports and gives to other tools. \
    When this Mac is on Tailscale, the other Macs on the tailnet can use the model too, at \
    http://<this Mac's tailnet name>/llm/<alias>/v1, and 'shawn llm use <alias>' on one of them points its agents \
    there. The model's server has no password, so every device on the tailnet can use it. --local keeps it to this Mac.
    """
    let options = [
        OptionSpec("backend", value: "NAME", choices: ["mlx", "lmstudio"], "mlx or lmstudio, instead of the registry's choice"),
        OptionSpec("ctx", value: "N", "Context length in tokens, instead of the registry's"),
        OptionSpec("port", value: "N", "Port to use (8080 for mlx, 1234 for LM Studio)"),
        OptionSpec("local", "Do not share it on the tailnet, and stop sharing it if it was"),
        OptionSpec("force", "Start it even when it probably does not fit in memory"),
        OptionSpec("dry-run", short: "n", "Show what would happen; start nothing"),
    ]

    /// Loading hundreds of gigabytes from disk takes a while.
    static let loadTimeout: TimeInterval = 1800

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        guard parsed.positionals.count == 1 else {
            context.fail("shawn \(name): needs one model, e.g. shawn llm serve <alias> ('shawn llm list' shows them all)")
            return ExitCode.usage
        }
        var numbers: [String: Int] = [:]
        for option in ["ctx", "port"] {
            guard let text = parsed.value(option) else { continue }
            guard let number = Int(text.replacingOccurrences(of: ",", with: "")), number > 0, option != "port" || number < 65_536 else {
                context.fail("shawn \(name): --\(option) needs a whole number (got '\(text)')")
                return ExitCode.usage
            }
            numbers[option] = number
        }

        let runtime = LLMRuntime(context: context)
        runtime.reportIssues()
        guard let entry = runtime.model(parsed.positionals[0], command: "serve") else { return ExitCode.failure }
        var backend = entry.backend
        if let text = parsed.value("backend") {
            guard let chosen = ModelBackend(rawValue: text) else {
                context.fail("shawn \(name): --backend must be mlx or lmstudio (got '\(text)')")
                return ExitCode.usage
            }
            backend = chosen
        }
        guard backend != .exo else {
            context.fail("shawn \(name): \(entry.alias) runs on exo. 'shawn llm cluster serve \(entry.alias)' loads it")
            return ExitCode.failure
        }
        guard entry.name(for: backend) != nil else {
            let key = backend == .lmstudio ? "lmstudio: <its key from 'lms ls'>" : "hf: <its Hugging Face repository>"
            context.fail("shawn \(name): \(entry.alias) has no name for \(backend.displayName). Add \(key) to its entry")
            return ExitCode.failure
        }

        let run = ServeRun(runtime: runtime, entry: entry, backend: backend, wantedContext: numbers["ctx"],
                           port: numbers["port"], local: parsed.has("local"), force: parsed.has("force"), dryRun: parsed.has("dry-run"))
        return await run.start()
    }
}

/// One `shawn llm serve`.
struct ServeRun {
    let runtime: LLMRuntime
    let entry: ModelEntry
    let backend: ModelBackend
    let wantedContext: Int?
    let port: Int?
    let local: Bool
    let force: Bool
    let dryRun: Bool

    private var context: CLIContext { runtime.context }
    private var style: Style { context.style }
    private func fail(_ text: String) -> Int32 {
        context.fail("shawn llm serve: \(text)")
        return ExitCode.failure
    }

    func start() async -> Int32 {
        let running = await runtime.running()
        let copies = LLMRuntime.copies(of: entry, in: running)
        if let other = copies.first(where: { $0.backend != backend }) {
            let holds = other.memory.map { " and holds \(ByteText.short($0))" } ?? ""
            return fail("\(other.backend.displayName) already has \(entry.alias) loaded\(holds). A second copy in \(backend.displayName) would take as much memory again. Stop the first one: shawn llm stop \(entry.alias)")
        }
        let others = running.filter { model in !copies.contains(model) }
        let used = others.compactMap(\.memory).reduce(0, +)
        switch backend {
        case .mlx: return await startMLX(current: copies.first, others: others, used: used)
        case .lmstudio: return await startLMStudio(current: copies.first, used: used)
        case .exo: return ExitCode.failure
        }
    }

    // MARK: Context

    /// The context to use, saying why when it is lower than asked. Nil after refusing a model that does not fit.
    private func chooseContext(_ model: LLMRuntime.OnDisk, maxContext: Int?, used: Int64, isRunning: Bool) -> Int? {
        let wanted = wantedContext ?? entry.context
        let limit = runtime.machine.gpuLimitBytes
        var shape = model.shape
        // Without the model's config.json, assume a full context takes a fifth of the weights, as the estimate does.
        if shape == nil, let maxContext { shape = ModelShape(maxContext: maxContext, bytesPerToken: model.sizeBytes / 5 / Int64(max(1, maxContext))) }
        // Even the shortest useful context is too much: the weights alone fill the memory.
        let least = min(ContextPlanner.floor, shape?.maxContext ?? ContextPlanner.floor)
        if MemoryEstimate(weights: model.sizeBytes, shape: shape, tokens: least).fit(limit: limit, alreadyUsed: used) == .tooBig, !isRunning {
            let problem = "\(entry.alias) probably does not fit: \(needs(model, shape: shape, tokens: least, used: used))"
            guard force else {
                context.fail("shawn llm serve: \(problem). --force starts it anyway")
                return nil
            }
            context.warn(problem)
        }
        if wantedContext != nil {
            // Somebody who names a number gets it, up to what the model can do.
            if let most = shape?.maxContext, wanted > most {
                context.warn("\(entry.alias) was made for \(LLMText.tokens(most)) tokens of context, so it gets that instead of \(LLMText.tokens(wanted))")
                return most
            }
            if wanted > least, MemoryEstimate(weights: model.sizeBytes, shape: shape, tokens: wanted).fit(limit: limit, alreadyUsed: used) == .tooBig {
                context.warn("a full context of \(LLMText.tokens(wanted)) tokens probably does not fit: \(needs(model, shape: shape, tokens: wanted, used: used))")
            }
            return wanted
        }
        let choice = ContextPlanner.choose(wanted: wanted, weights: model.sizeBytes, shape: shape, gpuLimit: limit, alreadyUsed: used)
        switch choice.limit {
        case .model: context.note("context: \(LLMText.tokens(choice.tokens)) tokens, the most \(entry.alias) was made for")
        case .memory: context.note("context: \(LLMText.tokens(choice.tokens)) tokens instead of \(LLMText.tokens(wanted)), to fit in memory (--ctx overrides this)")
        case nil: break
        }
        return choice.tokens
    }

    private func needs(_ model: LLMRuntime.OnDisk, shape: ModelShape?, tokens: Int, used: Int64) -> String {
        let estimate = MemoryEstimate(weights: model.sizeBytes, shape: shape, tokens: tokens)
        let rest = used > 0 ? ", and other models hold \(ByteText.short(used))" : ""
        return "it needs about \(ByteText.short(estimate.total)), the GPU can use \(ByteText.short(runtime.machine.gpuLimitBytes))\(rest)"
    }

    // MARK: mlx_lm.server

    private func startMLX(current: RunningModel?, others: [RunningModel], used: Int64) async -> Int32 {
        guard let repository = entry.hf else { return ExitCode.failure }
        guard let model = runtime.onDisk(entry, backend: .mlx, studioModels: []) else {
            return fail("\(entry.alias) is not downloaded. Get it with 'shawn llm pull \(entry.alias)'")
        }
        guard model.isComplete else {
            return fail("the download of \(entry.alias) is not complete. Finish it with 'shawn llm pull \(entry.alias)'")
        }
        guard let tokens = chooseContext(model, maxContext: model.shape?.maxContext, used: used, isRunning: current != nil) else { return ExitCode.failure }
        if let current {
            // The server has no context setting, so only the record can be out of date.
            return await alreadyServing(current, tokens: tokens)
        }

        let port = port ?? ModelBackend.mlx.defaultPort
        if let other = others.first(where: { $0.backend == .mlx && $0.port == port }) {
            return fail("port \(port) is serving \(other.name). Stop it first (shawn llm stop \(other.name)), or pick another port with --port")
        }
        guard !context.processes.isListening(port: port) else {
            return fail("another program is using port \(port). Pick another one with --port")
        }
        if let support = MLXSupport.installed(environment: context.environment), !support.supports(model.shape?.modelType) {
            return fail("the installed mlx-lm cannot run \(entry.alias) (its type is \(model.shape?.modelType ?? "unknown")). A newer one might: brew upgrade mlx-lm")
        }
        let tool = ToolLocator.find(MLXServer.program, environment: context.environment)
        guard tool != nil || dryRun else { return fail("mlx-lm is not installed. 'shawn llm setup' installs it") }

        let spare = Self.promptCacheBytes(gpuLimit: runtime.machine.gpuLimitBytes, used: used, weights: model.sizeBytes,
                                          context: model.shape?.contextBytes(tokens) ?? model.sizeBytes / 5)
        let arguments = ["--model", repository, "--host", "127.0.0.1", "--port", String(port), "--max-tokens", String(entry.maxOutput),
                         "--prompt-cache-bytes", String(spare)] + Self.lowMemory + ["--allowed-origins", "http://127.0.0.1:\(port)"]
        // Offline, so that a request for some other model is an error and not a download.
        var request = ProcessRequest(tool ?? MLXServer.program, arguments, environment: context.childEnvironment(["HF_HUB_OFFLINE": "1"]))
        request.currentDirectory = context.environment.home
        let log = runtime.files.log(entry.alias)
        if dryRun {
            context.out.line(style.muted(LLMText.dryRun) + " would run \(request.displayString)")
            let served = ServedModel(alias: entry.alias, backend: backend.rawValue, model: repository, apiModel: MLXServer.apiModel, context: tokens,
                                     maxOutput: entry.maxOutput, port: port, startedAt: context.services.clock.now())
            return await wouldRecord(served, log: log)
        }

        context.out.line(style.muted("loading \(entry.alias) (\(ByteText.short(model.sizeBytes))) in \(backend.displayName)…"))
        let pid: Int32
        switch context.launcher.start(request, log: log) {
        case .failure(let failure): return fail("\(failure)")
        case .success(let started): pid = started
        }
        let served = ServedModel(alias: entry.alias, backend: backend.rawValue, model: repository, apiModel: MLXServer.apiModel, context: tokens,
                                 maxOutput: entry.maxOutput, port: port, pid: pid, startedAt: context.services.clock.now())
        // Before the wait: after a Ctrl-C the server is still there, and 'stop' has to find it.
        guard save(served) else {
            _ = context.processes.signal(pid, SIGTERM)
            return ExitCode.failure
        }
        let readiness = await waitForMLX(pid: pid, port: port)
        guard readiness == .ready else {
            _ = context.processes.signal(pid, SIGTERM)
            try? runtime.record(nil, alias: entry.alias, backend: backend)
            let reason: String
            switch readiness {
            case .failed(let message): reason = message
            default: reason = "it did not answer within \(LLMText.duration(LLMServeCommand.loadTimeout))"
            }
            context.fail("shawn llm serve: \(entry.alias) did not start: \(reason)")
            for line in Self.tail(of: log) { context.err.line("  " + context.errorStyle.muted(line)) }
            context.err.line("the whole log: \(context.display(log))")
            return ExitCode.failure
        }
        return await ready(served)
    }

    /// Reads and answers one request at a time, and reads a prompt 512 tokens at a time instead of 2,048. A GPU that runs
    /// out of memory ends mlx_lm.server's worker for good, and two long prompts at once are how an agent gets there.
    static let lowMemory = ["--prompt-concurrency", "1", "--decode-concurrency", "1", "--prefill-step-size", "512"]

    /// The most mlx_lm.server may keep of finished conversations. One and a half full contexts, and half a gigabyte for what
    /// each copy takes whatever its length, so a short request in between does not push a long conversation out and make
    /// the model read it again. The server trims only when the next request starts and adds up to two copies until then,
    /// so on a full Mac this is less, to leave room for three full contexts besides the weights, the overhead and other
    /// models.
    static func promptCacheBytes(gpuLimit: Int64, used: Int64, weights: Int64, context: Int64) -> Int64 {
        let enough = context + context / 2 + 500_000_000
        let spare = gpuLimit - used - weights - MemoryEstimate.overhead - 3 * context
        return max(1_000_000_000, min(enough, spare))
    }

    private func waitForMLX(pid: Int32, port: Int) async -> LLMRuntime.Readiness {
        let deadline = Date().addingTimeInterval(LLMServeCommand.loadTimeout)
        guard let health = URL(string: "http://127.0.0.1:\(port)/health") else { return .timedOut }
        while await context.services.localHTTP.get(health)?.status != 200 {
            guard context.processes.isRunning(pid) else { return .failed("the server ended before it was ready") }
            guard Date() < deadline else { return .timedOut }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        // The reply arrives once the weights are loaded. A server that crashes on the way never sends one, so watch both.
        return await withTaskGroup(of: LLMRuntime.Readiness?.self) { group in
            group.addTask { [runtime] in
                await runtime.proveReady(baseURL: "http://127.0.0.1:\(port)/v1", apiModel: MLXServer.apiModel, timeout: max(1, deadline.timeIntervalSinceNow))
            }
            group.addTask { [processes = context.processes] in
                while !Task.isCancelled {
                    if !processes.isRunning(pid) { return .failed("the server ended while it was loading the model") }
                    try? await Task.sleep(nanoseconds: 500_000_000)
                }
                return nil
            }
            var result: LLMRuntime.Readiness = .timedOut
            for await answer in group {
                guard let answer else { continue }
                result = answer
                break
            }
            group.cancelAll()
            // A closed connection looks like no answer. A server that is gone explains it.
            if result == .timedOut, !context.processes.isRunning(pid) { return .failed("the server ended while it was loading the model") }
            return result
        }
    }

    static func tail(of log: URL, lines: Int = 8) -> [String] {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        return ANSIText.strip(text).split(separator: "\n").suffix(lines).map(String.init)
    }

    // MARK: LM Studio

    private func startLMStudio(current: RunningModel?, used: Int64) async -> Int32 {
        guard let key = entry.lmstudio else { return ExitCode.failure }
        let studio = runtime.lmstudio
        guard studio.tool != nil else {
            return fail("LM Studio is not installed, or has never been opened. 'shawn llm setup' installs it")
        }
        guard let downloaded = await studio.downloaded() else {
            return fail("LM Studio did not say which models it has. Open the app once, then try again")
        }
        guard let model = runtime.onDisk(entry, backend: .lmstudio, studioModels: downloaded) else {
            return fail("LM Studio has not downloaded \(key). Get it with 'shawn llm pull \(entry.alias)'")
        }
        let most = downloaded.first { $0.modelKey.lowercased() == key.lowercased() }?.maxContextLength
        guard let tokens = chooseContext(model, maxContext: most, used: used, isRunning: current != nil) else { return ExitCode.failure }
        let server = await studio.server()
        let serverPort = server?.running == true ? server?.port ?? ModelBackend.lmstudio.defaultPort : port ?? ModelBackend.lmstudio.defaultPort
        if let port, port != serverPort {
            return fail("LM Studio's server already runs on port \(serverPort), and it has only one")
        }
        if let current, current.context == tokens, current.isReachable { return await alreadyServing(current, tokens: tokens) }
        if let current, current.context != tokens, current.isBusy {
            return fail("LM Studio is answering a request with \(entry.alias) right now, and changing its context length means loading it again. Try once it is done")
        }

        var steps: [[String]] = []
        var identifier = current?.apiModel ?? entry.alias
        if server?.running != true { steps.append(["server", "start", "--port", String(serverPort)]) }
        if current == nil || current?.context != tokens {
            // LM Studio cannot change the context of a loaded model, and a second load would be a second copy.
            if let current {
                steps.append(["unload", current.apiModel])
                context.note("\(entry.alias) is loaded with \(current.context.map(LLMText.tokens) ?? "an unknown number of") tokens of context, so LM Studio loads it again")
            }
            identifier = entry.alias
            steps.append(["load", key, "--context-length", String(tokens), "--identifier", identifier, "-y"])
        }
        if dryRun {
            for step in steps { context.out.line(style.muted(LLMText.dryRun) + " would run \(Shell.join(["lms"] + step))") }
            let served = ServedModel(alias: entry.alias, backend: backend.rawValue, model: key, apiModel: identifier, context: tokens,
                                     maxOutput: entry.maxOutput, port: serverPort, startedAt: context.services.clock.now())
            return await wouldRecord(served, log: nil)
        }
        context.out.line(style.muted("loading \(entry.alias) (\(ByteText.short(model.sizeBytes))) in \(backend.displayName)…"))
        for step in steps {
            let result = await studio.run(step, timeout: step[0] == "load" ? LLMServeCommand.loadTimeout : 60)
            guard result.succeeded else {
                return fail("'\(Shell.join(["lms"] + step))' failed: \(result.timedOut ? "it took too long" : result.tail())")
            }
        }
        let earlier = runtime.files.loadServed().contains { $0.backend == backend.rawValue && $0.startedServer }
        let served = ServedModel(alias: entry.alias, backend: backend.rawValue, model: key, apiModel: identifier, context: tokens, maxOutput: entry.maxOutput,
                                 port: serverPort, startedAt: context.services.clock.now(), startedServer: server?.running != true || earlier)
        guard save(served) else { return ExitCode.failure }
        switch await runtime.proveReady(baseURL: "http://127.0.0.1:\(serverPort)/v1", apiModel: identifier, timeout: 300) {
        case .ready: return await ready(served)
        case .failed(let message): return fail("LM Studio loaded \(entry.alias), but it does not answer: \(message)")
        case .timedOut: return fail("LM Studio loaded \(entry.alias), but it did not answer within 5m")
        }
    }

    // MARK: Results

    private func save(_ served: ServedModel) -> Bool {
        do {
            try runtime.record(served, alias: entry.alias, backend: backend)
            return true
        } catch {
            context.fail("shawn llm serve: could not write \(context.display(runtime.files.state)): \(error.localizedDescription)")
            return false
        }
    }

    private func wouldRecord(_ served: ServedModel, log: URL?) async -> Int32 {
        context.out.line(style.muted(LLMText.dryRun) + " would wait for a reply, then record \(entry.alias) with \(LLMText.tokens(served.context)) tokens of context in \(context.display(runtime.files.state))")
        if let log { context.out.line(style.muted(LLMText.dryRun) + " would log to \(context.display(log))") }
        await shareOnTailnet(served)
        return ExitCode.ok
    }

    private func alreadyServing(_ current: RunningModel, tokens: Int) async -> Int32 {
        let served = ServedModel(alias: entry.alias, backend: backend.rawValue, model: current.model, apiModel: current.apiModel, context: tokens,
                                 maxOutput: entry.maxOutput, port: current.port, pid: current.pid,
                                 startedAt: current.served?.startedAt ?? context.services.clock.now(), startedServer: current.served?.startedServer ?? false)
        if dryRun {
            context.out.line(style.muted("· \(entry.alias) is already running; nothing to start"))
            await shareOnTailnet(served)
            return ExitCode.ok
        }
        if served != current.served, !save(served) { return ExitCode.failure }
        context.out.line(style.muted("· \(entry.alias) was already running"))
        return await ready(served)
    }

    private func ready(_ served: ServedModel) async -> Int32 {
        context.out.line(style.ok("✓") + " \(style.accent(entry.alias)) is ready on http://127.0.0.1:\(served.port)/v1")
        context.out.line(style.muted("  model \"\(served.apiModel)\" · \(LLMText.tokens(served.context)) tokens of context · \(backend.displayName)\(served.pid.map { " · PID \($0)" } ?? "")"))
        await shareOnTailnet(served)
        return ExitCode.ok
    }

    // MARK: Tailnet

    /// Shares the model with the other Macs on the tailnet, or with --local stops sharing it. Says nothing without
    /// Tailscale. Not being able to share it is only a warning, because the model runs either way.
    private func shareOnTailnet(_ served: ServedModel) async {
        let tailnet = Tailnet(context: context)
        guard let status = await tailnet.status() else { return }
        if let problem = Tailnet.problem(status) {
            if !local { context.out.line(style.muted("· \(problem), so only this Mac can reach \(entry.alias)")) }
            return
        }
        guard let me = status.me else { return }
        let handlers = await tailnet.handlers(on: me)
        let steps = local ? Tailnet.unshareSteps([entry.alias], handlers: handlers) : Tailnet.shareSteps(served, handlers: handlers)
        let address = "http://\(me.dnsName)\(Tailnet.path(entry.alias))/v1"
        if dryRun {
            for step in steps {
                context.out.line(style.muted(LLMText.dryRun) + " would run \(tailnet.request(step)?.displayString ?? Shell.join(["tailscale"] + step))")
            }
            if !local, steps.isEmpty { context.out.line(style.muted("· already shared on your tailnet at \(address)")) }
            return
        }
        if local {
            guard !steps.isEmpty else { return }
            if let problem = await tailnet.run(steps) {
                context.warn("could not stop sharing \(entry.alias) on your tailnet: \(problem)")
            } else {
                context.out.line(style.ok("✓") + " stopped sharing \(entry.alias) on your tailnet")
            }
            return
        }
        if let problem = await tailnet.run(steps) {
            context.warn("could not share \(entry.alias) on your tailnet, so only this Mac can reach it: \(problem)")
            return
        }
        context.out.line(style.ok("✓") + " shared on your tailnet at \(address)")
        context.out.line(style.muted("  On another Mac on the tailnet, 'shawn llm use \(entry.alias)' points its agents here. --local keeps it to this Mac"))
    }
}
