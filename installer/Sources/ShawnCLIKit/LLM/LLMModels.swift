import Foundation
import ShawnCore
import ShawnLLM

struct LLMListCommand: BuiltinCommand {
    let name = "llm list"
    let section = BuiltinSection.models
    let summary = "The models in the registry, which are downloaded, and whether they fit this Mac"
    let usage = "[--names]"
    let details: String? = """
    The context column is what 'shawn llm serve' would use: the registry's number, lowered to the model's own maximum \
    and to what fits next to nothing else. The estimate counts the weights, a full context and 1 GB for the server. \
    It asks Hugging Face for the size of a model that is not downloaded, once.
    """
    let options = [OptionSpec("names", "Only the aliases, one per line")]

    private struct Row {
        var entry: ModelEntry
        var isDownloaded = false
        var isPartial = false
        var size: Int64?
        var shape: ModelShape?
    }

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        let runtime = LLMRuntime(context: context)
        if parsed.has("names") {
            for model in runtime.registry.models { context.out.line(model.alias) }
            return ExitCode.ok
        }
        runtime.reportIssues()
        guard !runtime.registry.models.isEmpty else {
            context.out.line("There are no models yet. Add one with 'shawn llm pull <owner/name>', or in \(context.display(ModelRegistry.localFile(environment: context.environment))).")
            return runtime.registry.hasErrors ? ExitCode.failure : ExitCode.ok
        }
        let (rows, problem) = await rows(runtime)
        let style = context.style
        var table = TextTable(header: ["MODEL", "BACKEND", "SIZE", "CONTEXT", "DOWNLOADED", "FIT", "ABOUT"])
        var fits: [ModelFit] = []
        for row in rows {
            let choice = ContextPlanner.choose(wanted: row.entry.context, weights: row.size, shape: row.shape, gpuLimit: runtime.machine.gpuLimitBytes)
            let fit = row.size.map { MemoryEstimate(weights: $0, shape: row.shape, tokens: choice.tokens).fit(limit: runtime.machine.gpuLimitBytes) } ?? .unknown
            fits.append(fit)
            let about = row.entry.tags + [row.entry.notes, row.entry.isLocal ? "only on this Mac" : nil].compactMap { $0 }
            table.rows.append([row.entry.alias, row.entry.backend.rawValue, row.size.map(ByteText.short) ?? "?", LLMText.tokens(choice.tokens),
                               row.isPartial ? "partly" : (row.isDownloaded ? "yes" : "no"),
                               row.entry.isClusterOnly && fit != .fits ? "needs a cluster" : fit.label, about.joined(separator: ", ")])
        }
        let lines = table.lines { row, column, text in
            guard let row else { return style.muted(text) }
            switch column {
            case 0: return style.accent(text)
            case 4: return rows[row].isDownloaded ? style.ok(text) : style.muted(text)
            case 5:
                switch fits[row] {
                case .fits: return style.ok(text)
                case .tight: return style.warn(text)
                case .tooBig: return style.bad(text)
                case .unknown: return style.muted(text)
                }
            case 6: return style.muted(text)
            default: return text
            }
        }
        for line in lines { context.out.line(line.replacingOccurrences(of: " +$", with: "", options: .regularExpression)) }
        context.out.line("")
        let machine = runtime.machine
        context.out.line(style.muted("This Mac: \(machine.chip), \(ByteText.memory(machine.memoryBytes)) of memory, of which the GPU can use \(ByteText.short(machine.gpuLimitBytes))"))
        if let problem { context.out.line(style.muted("? means the size is unknown: \(problem)")) }
        return ExitCode.ok
    }

    private func rows(_ runtime: LLMRuntime) async -> (rows: [Row], problem: String?) {
        let context = runtime.context
        // Asking lms can start LM Studio, so only ask while it runs.
        let studioIsRunning = LMStudio.isRunning(await context.processes.all())
        let wantsStudio = runtime.registry.models.contains { $0.backend == .lmstudio }
        let studioModels = studioIsRunning && wantsStudio ? await runtime.lmstudio.downloaded() ?? [] : []
        var rows = runtime.registry.models.map { entry -> Row in
            var row = Row(entry: entry)
            if let disk = runtime.onDisk(entry, backend: entry.backend, studioModels: studioModels) {
                row.isDownloaded = disk.isComplete
                row.isPartial = !disk.isComplete
                if disk.isComplete { row.size = disk.sizeBytes }
                row.shape = disk.shape
            } else if entry.backend == .lmstudio, let hf = entry.hf, let folder = ModelFolder.read(runtime.lmstudio.modelsDirectory.appendingPathComponent(hf)) {
                row.isDownloaded = folder.isComplete
                row.isPartial = !folder.isComplete
                row.size = folder.sizeBytes
                row.shape = folder.shape
            }
            return row
        }

        var sizes = runtime.files.loadSizes()
        let unknown = Set(rows.filter { $0.size == nil }.compactMap(\.entry.hf)).subtracting(sizes.keys)
        var problem: String?
        if !unknown.isEmpty {
            let catalog = context.modelCatalog
            let answers = await withTaskGroup(of: (String, Result<Int64, Error>).self) { group in
                for repository in unknown {
                    group.addTask {
                        do { return (repository, .success(try await catalog.size(of: repository))) } catch { return (repository, .failure(error)) }
                    }
                }
                return await group.reduce(into: [(String, Result<Int64, Error>)]()) { $0.append($1) }
            }
            for (repository, answer) in answers {
                switch answer {
                case .success(let size): sizes[repository] = size
                case .failure(let error): problem = "\(error)"
                }
            }
            runtime.files.saveSizes(sizes)
        }
        for index in rows.indices where rows[index].size == nil { rows[index].size = rows[index].entry.hf.flatMap { sizes[$0] } }
        return (rows, problem)
    }
}

struct LLMPullCommand: BuiltinCommand {
    let name = "llm pull"
    let section = BuiltinSection.models
    let summary = "Download a model"
    let usage = "<alias|owner/name> [--backend mlx|lmstudio] [--dry-run]"
    let details: String? = """
    mlx models go to Hugging Face's cache, where mlx_lm.server looks for them, and LM Studio downloads its own. \
    A Hugging Face repository that is not in the registry, such as mlx-community/Qwen3-8B-4bit, is added to \
    ~/.config/shawn/llm.yaml on this Mac under its own name. A download that was cut short picks up where it stopped.
    """
    let options = [
        OptionSpec("backend", value: "NAME", choices: ["mlx", "lmstudio"], "mlx or lmstudio, instead of the registry's choice"),
        OptionSpec("dry-run", short: "n", "Show what would happen; download nothing"),
    ]

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        guard parsed.positionals.count == 1 else {
            context.fail("shawn \(name): needs one model, e.g. shawn llm pull <alias> ('shawn llm list' shows them all)")
            return ExitCode.usage
        }
        let runtime = LLMRuntime(context: context)
        runtime.reportIssues()
        let word = parsed.positionals[0]
        let entry: ModelEntry, isNew: Bool
        if let known = runtime.registry.model(word) ?? runtime.registry.model(repository: word) {
            (entry, isNew) = (known, false)
        } else if ModelRegistry.isValidRepository(word) {
            (entry, isNew) = (ModelEntry(alias: runtime.registry.freeAlias(for: word), hf: word, isLocal: true), true)
        } else {
            _ = runtime.model(word, command: "pull")
            return ExitCode.failure
        }
        var backend = entry.backend
        if let text = parsed.value("backend") {
            guard let chosen = ModelBackend(rawValue: text), chosen != .exo else {
                context.fail("shawn \(name): --backend must be mlx or lmstudio (got '\(text)')")
                return ExitCode.usage
            }
            backend = chosen
        }
        let dryRun = parsed.has("dry-run")
        return backend == .lmstudio ? await pullWithStudio(entry, runtime: runtime, dryRun: dryRun)
                                    : await pullFromHub(entry, isNew: isNew, backend: backend, runtime: runtime, dryRun: dryRun)
    }

    private func pullFromHub(_ entry: ModelEntry, isNew: Bool, backend: ModelBackend, runtime: LLMRuntime, dryRun: Bool) async -> Int32 {
        let context = runtime.context, style = context.style
        guard let repository = entry.hf else {
            context.fail("shawn \(name): \(entry.alias) has no Hugging Face repository ('hf:') to download")
            return ExitCode.failure
        }
        let isDownloaded = runtime.cache.model(repository)?.isComplete == true
        var size: Int64?
        if !isDownloaded {
            let catalog = context.modelCatalog
            do {
                size = try await catalog.size(of: repository)
            } catch {
                context.fail("shawn \(name): \(error)")
                return ExitCode.failure
            }
            // exo has its own list of models it runs.
            if backend == .mlx, let type = (try? await catalog.shape(of: repository))?.modelType, let support = await catalog.supportedModels(), !support.supports(type) {
                context.fail("shawn \(name): mlx-lm cannot run \(entry.alias) (its type is \(type)), so nothing was downloaded. A newer mlx-lm might: brew upgrade mlx-lm")
                return ExitCode.failure
            }
            if let size, !entry.isClusterOnly {
                let fit = MemoryEstimate(weights: size, context: 0).fit(limit: runtime.machine.gpuLimitBytes)
                if fit == .tooBig {
                    context.warn("\(entry.alias) is \(ByteText.short(size)), and the GPU can use \(ByteText.short(runtime.machine.gpuLimitBytes)), so this Mac cannot run it")
                }
            }
        }

        let action = ModelDownloadAction(repository: repository, alias: entry.alias, addsToLocalFile: isNew, sizeBytes: size)
        let step = ModelDownloadAction.step(id: "pull", title: "Download \(entry.alias)", downloads: [action])
        let root = context.configLocation()?.url ?? context.environment.home
        let config = InstallerConfig(root: root, meta: context.lightConfig()?.meta ?? ConfigMeta(schema: ShawnCore.schemaVersion, name: "Dotfiles"),
                                     steps: [], source: .local(root.path))
        let plan = InstallPlan.build(config: config, registry: context.registry, environment: context.environment).ending(with: step)
        let summary = await LLMEngine.run(plan, dryRun: dryRun, context: context)
        if summary.wasCancelled { return ExitCode.interrupted }
        guard summary.failures.isEmpty else { return ExitCode.failure }
        if !dryRun { context.out.line(style.muted("Start it with 'shawn llm serve \(entry.alias)'.")) }
        return ExitCode.ok
    }

    private func pullWithStudio(_ entry: ModelEntry, runtime: LLMRuntime, dryRun: Bool) async -> Int32 {
        let context = runtime.context, style = context.style
        let studio = runtime.lmstudio
        // With the full address lms has nothing to ask about, and --mlx rules out the other format.
        let source = entry.hf.map { "https://huggingface.co/\($0)" } ?? entry.lmstudio ?? ""
        guard let request = studio.request(["get", source, "--mlx", "-y"]) else {
            context.fail("shawn \(name): LM Studio is not installed, or has never been opened. 'shawn llm setup' installs it")
            return ExitCode.failure
        }
        if dryRun {
            context.out.line(style.muted(LLMText.dryRun) + " would run \(request.displayString)")
            return ExitCode.ok
        }
        if let key = entry.lmstudio, await studio.downloaded()?.contains(where: { $0.modelKey.lowercased() == key.lowercased() }) == true {
            context.out.line(style.muted("· LM Studio already has \(entry.alias)"))
            return ExitCode.ok
        }
        context.out.line(style.muted("▶ \(request.displayString)"))
        var attached = request
        attached.timeout = nil
        let status = await context.launcher.interactive(attached)
        guard status == 0 else {
            context.fail("shawn \(name): LM Studio did not download \(entry.alias)")
            return status == ExitCode.interrupted ? ExitCode.interrupted : ExitCode.failure
        }
        if entry.lmstudio == nil {
            context.out.line("LM Studio names the model itself. Find its key with 'lms ls', and add it as 'lmstudio:' to \(entry.alias)'s entry.")
        } else {
            context.out.line(style.muted("Start it with 'shawn llm serve \(entry.alias)'."))
        }
        return ExitCode.ok
    }
}

/// Runs a small plan with the installer's engine: the same checks, progress lines, log file and Ctrl-C as `shawn add`.
enum LLMEngine {
    static func run(_ plan: InstallPlan, dryRun: Bool, context: CLIContext) async -> InstallSummary {
        let interactive = context.terminal.stdinIsTTY || context.terminal.stderrIsTTY
        let engine = InstallEngine(plan: plan, environment: context.environment, options: RunOptions(dryRun: dryRun),
                                   interaction: context.interaction(TerminalInteraction.Options(assumeYes: false, allowPrompts: interactive && !dryRun)))
        let selection = Selection(itemOverrides: Dictionary(plan.allItems.map { ($0.id, true) }, uniquingKeysWith: { first, _ in first }))
        let renderer = InstallRenderer(plan: plan, selection: selection, fun: context.fun, terminal: context.terminal, out: context.out, desktop: nil)
        return await InstallCommand.run(engine: engine, selection: selection, renderer: renderer, catchInterrupts: interactive, context: context)
    }
}
