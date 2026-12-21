import Foundation
import ShawnCore
import ShawnLLM

struct LLMUseCommand: BuiltinCommand {
    let name = "llm use"
    let section = BuiltinSection.models
    let summary = "Point OpenCode and Pi at a local model"
    let usage = "<alias> [--agent opencode|pi|all] [--on MAC] [--dry-run]"
    let details: String? = """
    Adds the model to each agent's settings under the provider 'local' and makes it the default model. Other \
    providers and settings stay as they are, comments included. Each file is backed up to ~/.shawn/backups before it \
    changes, and running it again changes nothing. With a context under about 96,000 tokens it also lowers how much \
    each agent keeps when it compacts a conversation. --dry-run prints the changes as a diff. A model running on this \
    Mac comes first. Without one, it looks for the model on the other Macs on your tailnet, where 'shawn llm serve' \
    shares it, and uses that Mac's address. --on picks the Mac by its tailnet name, such as studio.
    """
    let options = [
        OptionSpec("agent", value: "NAME", choices: ["opencode", "pi", "all"], "The agent to set up: opencode, pi, or all (the default)"),
        OptionSpec("on", value: "MAC", "Use the model another Mac on the tailnet shares, even when this Mac runs it too"),
        OptionSpec("dry-run", short: "n", "Print the changes as a diff; write nothing"),
    ]

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        guard parsed.positionals.count == 1, let alias = parsed.positionals.first else {
            context.fail("shawn \(name): name one model ('shawn llm list' shows them)")
            return ExitCode.usage
        }
        let agents: [CodingAgent]
        switch parsed.value("agent") ?? "all" {
        case "all": agents = CodingAgent.allCases
        case let word:
            guard let agent = CodingAgent(rawValue: word) else {
                context.fail("shawn \(name): --agent takes opencode, pi or all, not '\(word)'")
                return ExitCode.usage
            }
            agents = [agent]
        }
        let runtime = LLMRuntime(context: context)
        runtime.reportIssues()
        let mac = parsed.value("on")
        let model: AgentModel
        if mac == nil, let entry = runtime.registry.model(alias), let local = await running(entry, runtime: runtime) {
            model = local
        } else {
            let name = runtime.registry.model(alias)?.alias ?? alias
            switch await remote(name, on: mac, runtime: runtime) {
            case .found(let found): model = found
            case .failed: return ExitCode.failure
            case .missing:
                guard let entry = runtime.model(alias, command: "use") else { return ExitCode.usage }
                guard let target = notRunning(entry, runtime: runtime) else { return ExitCode.failure }
                model = target
            }
        }
        return UseRun(context: context, files: AgentFiles(environment: context.environment), agents: agents, model: model,
                      dryRun: parsed.has("dry-run")).start()
    }

    /// Where and how this Mac serves the model, when it does.
    private func running(_ entry: ModelEntry, runtime: LLMRuntime) async -> AgentModel? {
        let context = runtime.context, style = context.style
        guard let copy = await runtime.running().first(where: { $0.alias == entry.alias }) else { return nil }
        if !copy.isReachable {
            context.out.line(style.warn("!") + " LM Studio has \(entry.alias) loaded, but its server is off. 'shawn llm serve \(entry.alias)' turns it on")
        }
        return AgentModel(alias: entry.alias, baseURL: copy.baseURL, apiModel: copy.apiModel,
                          context: copy.served?.context ?? copy.context ?? entry.context, maxOutput: copy.served?.maxOutput ?? entry.maxOutput)
    }

    private enum Remote { case found(AgentModel), missing, failed }

    /// The model another Mac on the tailnet shares. Without --on, a model no Mac shares is no failure, since this Mac can still serve it.
    private func remote(_ alias: String, on name: String?, runtime: LLMRuntime) async -> Remote {
        let context = runtime.context, style = context.style
        let fail = { (text: String) -> Remote in
            context.fail("shawn \(self.name): \(text)")
            return .failed
        }
        let tailnet = Tailnet(context: context)
        let status = await tailnet.status()
        guard let status, status.isConnected else {
            guard name != nil else { return .missing }
            return fail(status == nil ? "--on needs Tailscale, which is not installed or does not answer" : "--on needs Tailscale, which is not connected")
        }
        var macs = status.otherMacs
        if let name {
            if status.me?.isCalled(name) == true { return fail("\(name) is this Mac. Without --on, use takes the model running here") }
            guard let mac = status.peers.first(where: { $0.isCalled(name) }) else { return fail("there is no Mac called \(name) on your tailnet") }
            guard mac.online else { return fail("\(mac.label) is offline") }
            macs = [mac]
        }
        let offers = await tailnet.offers(from: macs).filter { offer in offer.models.contains { $0.alias == alias } }
        for (index, offer) in offers.enumerated() {
            guard let shared = offer.models.first(where: { $0.alias == alias }) else { continue }
            guard await tailnet.answers(offer, alias: alias) else {
                context.warn("\(offer.device.label) shares \(alias), but it does not answer. 'shawn llm serve \(alias)' on it starts it again")
                continue
            }
            context.out.line(style.ok("✓") + " \(alias) runs on \(offer.device.label), so the agents use it over Tailscale")
            let others = offers.dropFirst(index + 1).map(\.device.label)
            if !others.isEmpty { context.note("\(others.joined(separator: ", ")) \(others.count == 1 ? "shares" : "share") it too. --on picks the Mac") }
            return .found(AgentModel(alias: alias, baseURL: offer.baseURL(alias), apiModel: shared.apiModel,
                                     context: shared.context, maxOutput: shared.maxOutput))
        }
        if let name, offers.isEmpty { return fail("\(macs.first?.label ?? name) does not share \(alias). 'shawn llm serve \(alias)' on it shares it") }
        return name == nil ? .missing : .failed
    }

    /// Where the model would be once `serve` starts it on this Mac.
    private func notRunning(_ entry: ModelEntry, runtime: LLMRuntime) -> AgentModel? {
        let context = runtime.context, style = context.style
        let backend = entry.backend
        guard backend != .exo || entry.hf != nil else {
            context.fail("shawn \(name): \(entry.alias) runs on exo, which needs an hf: repository in its entry")
            return nil
        }
        var tokens = entry.context
        if backend == .mlx, let most = runtime.onDisk(entry, backend: .mlx, studioModels: [])?.shape?.maxContext, most > 0 { tokens = min(tokens, most) }
        if backend == .exo {
            context.out.line(style.muted("· \(entry.alias) is not running. 'shawn llm cluster serve \(entry.alias)' loads it on exo"))
        } else {
            context.out.line(style.muted("· \(entry.alias) is not running. 'shawn llm serve \(entry.alias)' starts it; it can choose a shorter context "
                + "when memory is short, so run 'shawn llm use \(entry.alias)' again after it starts"))
        }
        let apiModel = switch backend {
        case .mlx: MLXServer.apiModel
        case .lmstudio: entry.alias
        case .exo: entry.hf ?? entry.alias
        }
        return AgentModel(alias: entry.alias, baseURL: "http://127.0.0.1:\(backend.defaultPort)/v1", apiModel: apiModel, context: tokens, maxOutput: entry.maxOutput)
    }
}

/// The settings files `use` edits.
struct AgentFiles {
    let opencode: URL
    /// The other spelling, when both `opencode.json` and `opencode.jsonc` exist.
    let opencodeAlso: URL?
    /// `$PI_CODING_AGENT_DIR`, or `~/.pi/agent` without it.
    let piFolder: URL
    let piModels: URL
    let piSettings: URL
    /// `~/.shawn/llm/agents.json`: what `use` changed that it may change back.
    let record: URL

    init(environment: SystemEnvironment) {
        let variables = environment.baseEnvironment
        let config = variables["XDG_CONFIG_HOME"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? environment.home.appendingPathComponent(".config")
        let folder = config.appendingPathComponent("opencode")
        let json = folder.appendingPathComponent("opencode.json")
        let jsonc = folder.appendingPathComponent("opencode.jsonc")
        let exists = { (url: URL) in FileManager.default.fileExists(atPath: url.path) }
        switch (exists(jsonc), exists(json)) {
        case (true, true): opencode = jsonc; opencodeAlso = json
        case (false, true): opencode = json; opencodeAlso = nil
        default: opencode = jsonc; opencodeAlso = nil
        }
        piFolder = variables["PI_CODING_AGENT_DIR"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? environment.home.appendingPathComponent(".pi/agent")
        piModels = piFolder.appendingPathComponent("models.json")
        piSettings = piFolder.appendingPathComponent("settings.json")
        record = environment.stateDirectory.appendingPathComponent("llm/agents.json")
    }
}

/// What `use` remembers between runs.
struct AgentRecord: Codable, Equatable {
    var opencodeKeep: OpenCodeConfig.KeepRecord?

    static func load(_ url: URL) -> AgentRecord {
        FileManager.default.contents(atPath: url.path).flatMap { try? JSONDecoder().decode(AgentRecord.self, from: $0) } ?? AgentRecord()
    }

    func save(to url: URL) throws {
        guard self != AgentRecord() else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

struct UseRun {
    let context: CLIContext
    let files: AgentFiles
    let agents: [CodingAgent]
    let model: AgentModel
    let dryRun: Bool

    /// One file's text before and after.
    private struct Edit {
        let agent: CodingAgent
        let url: URL
        let before: String?
        let after: String
        var changes: Bool { before != after }
    }

    func start() -> Int32 {
        let style = context.style
        let record = AgentRecord.load(files.record)
        var newRecord = record
        var edits: [Edit] = []
        var notes: [String] = []
        var failed = false

        // Every file is read and planned before any is written, so one that cannot be read leaves them all alone.
        for agent in agents {
            do {
                switch agent {
                case .opencode:
                    if let also = files.opencodeAlso {
                        notes.append("both \(display(files.opencode)) and \(display(also)) exist; this changes the first")
                    }
                    let before = try read(files.opencode)
                    let result = try within(files.opencode) { try OpenCodeConfig.apply(model, to: try JSONCText(before ?? ""), record: record.opencodeKeep) }
                    edits.append(Edit(agent: agent, url: files.opencode, before: before, after: result.text.text))
                    newRecord.opencodeKeep = result.record
                    if let previous = result.previousModel { notes.append("OpenCode's default model was \(previous)") }
                    if let keep = OpenCodeConfig.keepTokens(model), result.text.value(at: ["compaction", "keep", "tokens"])?.int == keep {
                        notes.append("OpenCode keeps \(LLMText.tokens(keep)) tokens when it compacts, for every model, until a model with a larger context is in use")
                    }
                case .pi:
                    let models = try read(files.piModels)
                    let settings = try read(files.piSettings)
                    let newModels = try within(files.piModels) { try PiConfig.applyModels(model, to: try JSONCText(models ?? "")) }
                    let newSettings = try within(files.piSettings) { try PiConfig.applySettings(model, to: try JSONCText(settings ?? "")) }
                    edits.append(Edit(agent: agent, url: files.piModels, before: models, after: newModels.text))
                    edits.append(Edit(agent: agent, url: files.piSettings, before: settings, after: newSettings.text.text))
                    if let previous = newSettings.previousModel { notes.append("Pi's default model was \(previous)") }
                }
            } catch let problem as UseProblem {
                context.fail("shawn llm use: \(problem.message)")
                failed = true
            } catch {
                context.fail("shawn llm use: \(error)")
                failed = true
            }
        }
        guard !failed else { return ExitCode.failure }

        let changed = edits.filter(\.changes)
        let place = "\(model.baseURL), \(LLMText.tokens(model.context)) tokens"
        if changed.isEmpty {
            context.out.line(style.ok("✓") + " \(names) already \(agents.count == 1 ? "uses" : "use") \(style.accent("\(localProvider)/\(model.alias)")) (\(place)). Nothing changed")
            return ExitCode.ok
        }
        if dryRun {
            for edit in edits {
                guard edit.changes else {
                    context.out.line(style.muted("· \(display(edit.url)) is already set"))
                    continue
                }
                context.out.line(style.heading("\(LLMText.dryRun) would \(edit.before == nil ? "create" : "change") \(display(edit.url))"))
                for line in LineDiff.unified(from: edit.before ?? "", to: edit.after) {
                    switch line {
                    case .hunk(let text): context.out.line(style.accent(text))
                    case .same(let text): context.out.line(" " + text)
                    case .removed(let text): context.out.line(style.bad("-" + text))
                    case .added(let text): context.out.line(style.ok("+" + text))
                    }
                }
                context.out.line()
            }
            for note in notes { context.out.line(style.muted("· \(note)")) }
            context.out.line(style.muted("\(LLMText.dryRun) nothing was written"))
            return ExitCode.ok
        }

        let ops = FileOps(environment: context.environment)
        for edit in changed {
            do {
                let change = try ops.write(Data(edit.after.utf8), to: edit.url)
                var backup = ""
                if case .replaced(let location?) = change { backup = " (the old one is in \(display(location)))" }
                context.out.line(style.ok("✓") + " \(edit.before == nil ? "created" : "updated") \(display(edit.url))\(backup)")
            } catch {
                context.fail("shawn llm use: could not write \(display(edit.url)): \(error)")
                failed = true
            }
        }
        if !failed, newRecord != record {
            do { try newRecord.save(to: files.record) } catch { context.warn("could not save \(display(files.record)): \(error)") }
        }
        for note in notes { context.out.line(style.muted("· \(note)")) }
        guard !failed else { return ExitCode.failure }
        context.out.line(style.ok("✓") + " \(names) now \(agents.count == 1 ? "uses" : "use") \(style.accent("\(localProvider)/\(model.alias)")) (\(place))")
        return ExitCode.ok
    }

    private var names: String { agents.map(\.displayName).joined(separator: " and ") }

    private func display(_ url: URL) -> String { PathExpansion.abbreviate(url.path, home: context.environment.home) }

    /// The file's text, nil when it does not exist yet.
    private func read(_ url: URL) throws -> String? {
        let ops = FileOps(environment: context.environment, dryRun: true)
        if ops.isSymlink(url) || ops.symlinkedAncestor(of: url) != nil {
            let link = ops.isSymlink(url) ? url : ops.symlinkedAncestor(of: url)!
            throw UseProblem("\(display(link)) is a link to \(display(link.resolvingSymlinksInPath())), and 'shawn llm use' does not write through links. "
                + "Change the file it points to by hand, or replace the link with a copy")
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        guard let data = FileManager.default.contents(atPath: url.path), let text = String(data: data, encoding: .utf8) else {
            throw UseProblem("could not read \(display(url)) as text")
        }
        return text
    }

    /// Names the file in what is wrong with it.
    private func within<T>(_ url: URL, _ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as JSONCError {
            throw UseProblem("\(display(url)), \(error). Fix it, then run this again; nothing was changed")
        }
    }
}

private struct UseProblem: Error {
    let message: String
    init(_ message: String) { self.message = message }
}
