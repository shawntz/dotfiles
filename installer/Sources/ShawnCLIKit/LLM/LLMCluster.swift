import Foundation
import ShawnCore
import ShawnLLM

/// exo's API on this Mac, as exo 1.0.71 has it.
struct ExoAPI {
    static let port = ModelBackend.exo.defaultPort
    static let dashboard = "http://localhost:\(port)/"
    let http: any LocalHTTP

    static func url(_ path: String) -> URL { URL(string: "http://127.0.0.1:\(port)\(path)")! }

    /// This Mac's id in the cluster, or nil when exo is not running.
    func nodeID(timeout: TimeInterval = 2) async -> String? {
        guard let (status, body) = await http.get(Self.url("/node_id"), timeout: timeout), status == 200 else { return nil }
        return (try? JSONSerialization.jsonObject(with: body, options: .fragmentsAllowed)) as? String
    }

    func state() async -> ExoCluster? {
        guard let (status, body) = await http.get(Self.url("/state"), timeout: 10), status == 200 else { return nil }
        return ExoCluster.parse(body)
    }

    struct OtherVersion: Equatable {
        var addresses: [String]
        /// `older_exo`, `wire_version` or `build`.
        var reason: String
    }

    /// Macs exo hears that cannot join because they run another version of it. Nil from an exo too old to say,
    /// which 1.0.71 is.
    func otherVersions() async -> [OtherVersion]? {
        guard let (status, body) = await http.get(Self.url("/v1/devices-on-other-versions"), timeout: 5), status == 200,
              let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else { return nil }
        return (object["devices"] as? [[String: Any]] ?? []).map {
            OtherVersion(addresses: $0["addresses"] as? [String] ?? [], reason: $0["reason"] as? String ?? "")
        }
    }

    struct Placement: Equatable {
        var model: String
        /// `Pipeline` or `Tensor`.
        var sharding: String
        /// `MlxRing` (TCP) or `MlxJaccl` (RDMA).
        var kind: String
        var minNodes: Int

        var json: [String: Any] { ["model_id": model, "sharding": sharding, "instance_meta": kind, "min_nodes": minNodes] }
    }

    /// Nil when exo can place the model; otherwise exo's reason, such as too little memory.
    func check(_ placement: Placement) async -> String? {
        var components = URLComponents(url: Self.url("/instance/placement"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "model_id", value: placement.model), URLQueryItem(name: "sharding", value: placement.sharding),
                                 URLQueryItem(name: "instance_meta", value: placement.kind), URLQueryItem(name: "min_nodes", value: String(placement.minNodes))]
        // exo asks Hugging Face about a model it has not seen before.
        guard let url = components.url, let (status, body) = await http.get(url, timeout: 120) else { return "exo did not answer" }
        return status == 200 ? nil : Self.detail(body, status: status)
    }

    func place(_ placement: Placement) async -> String? {
        guard let (status, body) = await http.post(Self.url("/place_instance"), json: placement.json, timeout: 120) else { return "exo did not answer" }
        return status == 200 ? nil : Self.detail(body, status: status)
    }

    func delete(instance: String) async -> String? {
        let id = instance.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? instance
        guard let (status, body) = await http.send("DELETE", Self.url("/instance/\(id)"), body: nil, timeout: 30) else { return "exo did not answer" }
        return status == 200 ? nil : Self.detail(body, status: status)
    }

    /// FastAPI's `{"detail": "…"}`, or its list of problems when the request itself was wrong.
    static func detail(_ data: Data, status: Int) -> String {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        if let text = object?["detail"] as? String { return text }
        if let list = object?["detail"] as? [[String: Any]] { return list.compactMap { $0["msg"] as? String }.joined(separator: "; ") }
        return LLMRuntime.message(in: data) ?? "exo answered with status \(status)"
    }
}

struct LLMClusterCommand: BuiltinCommand {
    let name = "llm cluster"
    let section = BuiltinSection.models
    let summary = "Run one model on several Macs with exo"
    let usage = "init|status|serve [alias] [--nodes N] [--dry-run]"
    let details: String? = """
    exo splits a model across Macs on the same network or Thunderbolt cables. It helps only with a model too large \
    for one Mac: one that fits runs faster on that Mac alone. Nothing here changes system settings. 'shawn llm stop \
    <alias>' unloads a model from the cluster.
    """
    var subcommands: [(name: String, summary: String)] {
        [("init", "Check this Mac, open exo, and print what each Mac needs, RDMA included"),
         ("status", "The Macs in the cluster, what each lacks, and the models it runs"),
         ("serve", "Ask exo to load a model across the Macs; exo downloads what each is missing")]
    }
    let options = [
        OptionSpec("nodes", value: "N", "For serve: use at least N Macs (1 by default)"),
        OptionSpec("dry-run", short: "n", "Show what would happen; open, load and change nothing"),
    ]

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        let actions = subcommands.map(\.name)
        guard let action = parsed.positionals.first, actions.contains(action) else {
            let got = parsed.positionals.first.map { " (got '\($0)')" } ?? ""
            context.fail("shawn \(name): needs init, status or serve\(got)")
            return ExitCode.usage
        }
        let rest = Array(parsed.positionals.dropFirst())
        guard action == "serve" ? rest.count == 1 : rest.isEmpty else {
            context.fail(action == "serve" ? "shawn \(name) serve: needs one model, e.g. shawn llm cluster serve <alias>" : "shawn \(name) \(action): takes no model")
            return ExitCode.usage
        }
        var nodes = 1
        if let text = parsed.value("nodes") {
            guard let number = Int(text), number > 0 else {
                context.fail("shawn \(name): --nodes needs a whole number of Macs (got '\(text)')")
                return ExitCode.usage
            }
            nodes = number
        }
        let run = ClusterRun(runtime: LLMRuntime(context: context), dryRun: parsed.has("dry-run"))
        switch action {
        case "init": return await run.initialize()
        case "status": return await run.status()
        default: return await run.serve(rest[0], nodes: nodes)
        }
    }
}

/// One `shawn llm cluster`.
struct ClusterRun {
    let runtime: LLMRuntime
    let dryRun: Bool

    private var context: CLIContext { runtime.context }
    private var style: Style { context.style }
    private var exo: ExoAPI { ExoAPI(http: context.services.localHTTP) }
    private var installed: LLMProgram.Found? { LLMProgram.all.first { $0.name == "exo" }?.find(context) }

    private func fail(_ action: String, _ text: String) -> Int32 {
        context.fail("shawn llm cluster \(action): \(text)")
        return ExitCode.failure
    }

    private func row(_ mark: String, _ name: String, _ detail: String) {
        context.out.line("  \(mark) " + TextWidth.pad(name, to: 14) + style.muted(detail))
    }

    // MARK: init

    func initialize() async -> Int32 {
        let out = context.out, machine = runtime.machine
        let yes = style.ok("✓"), neutral = style.muted("·")
        let links = await LLMHardware.links(context: context)
        let copy = installed

        out.line(style.heading("This Mac"))
        row(yes, "chip", machine.chip + (machine.model.isEmpty ? "" : " (\(machine.model))"))
        row(yes, "memory", "\(ByteText.memory(machine.memoryBytes)), of which the GPU can use \(ByteText.short(machine.gpuLimitBytes))")
        if let speed = links.thunderbolt {
            row(speed >= ExoCluster.thunderbolt5 ? yes : neutral, "Thunderbolt",
                speed >= ExoCluster.thunderbolt5 ? "\(speed) Gb/s, Thunderbolt 5" : "\(speed) Gb/s, not Thunderbolt 5, so no RDMA")
        } else {
            row(neutral, "Thunderbolt", "macOS did not say")
        }
        row(links.rdma == "enabled" ? yes : neutral, "RDMA", links.rdma ?? "not on this Mac")
        guard let copy else {
            row(style.bad("✗"), "exo", "not installed. 'shawn llm setup --exo' installs it")
            out.line("")
            singleMacNote()
            out.line("")
            rdmaAdvice(links)
            return ExitCode.failure
        }
        row(yes, "exo", copy.version.map { "version \($0)" } ?? "installed")

        var node = await exo.nodeID()
        if node == nil {
            if dryRun {
                out.line("")
                out.line("\(LLMText.dryRun) would open EXO and wait for it to answer on port \(ExoAPI.port)")
            } else {
                context.services.desktop.open(copy.path)
                out.line(style.muted("  · opening EXO. The first time, macOS asks whether it may find devices on your local network: allow it, because that is how the Macs find each other"))
                for _ in 0..<60 {
                    if let id = await exo.nodeID() { node = id; break }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard node != nil else {
                    return fail("init", "EXO did not answer on port \(ExoAPI.port) within a minute. Its log is ~/.exo/exo_log/exo.log")
                }
            }
        }
        if node != nil { row(yes, "exo", "running, dashboard at \(ExoAPI.dashboard)") }

        let cluster = node == nil ? nil : await exo.state()
        if let cluster, cluster.nodes.count > 1 {
            out.line("")
            out.line("The cluster has \(cluster.nodes.count) Macs. 'shawn llm cluster status' shows what each lacks.")
        } else {
            out.line("")
            singleMacNote()
        }
        out.line("")
        out.line(style.heading("Adding a Mac"))
        out.line("  1. On it, run 'shawn llm setup --exo' (or install EXO from exolabs.net) and open EXO.")
        out.line("  2. Use the same exo on every Mac" + (copy.version.map { ": this one runs \($0)" } ?? "") + ". A Mac on another version does not join.")
        out.line("  3. Put the Macs on one network, or connect them with Thunderbolt cables.")
        out.line(style.muted("  The new Mac shows up in 'shawn llm cluster status' and in exo's dashboard within seconds."))
        out.line("")
        rdmaAdvice(links)
        return ExitCode.ok
    }

    /// RDMA is switched on in Recovery, so all shawn can do is say how.
    private func rdmaAdvice(_ links: LLMHardware.Links) {
        let out = context.out
        out.line(style.heading("RDMA"))
        guard let speed = links.thunderbolt, speed >= ExoCluster.thunderbolt5 else {
            let speed = links.thunderbolt.map { "runs at \($0) Gb/s" } ?? "speed is unknown"
            out.line("  This Mac's Thunderbolt \(speed). RDMA needs Thunderbolt 5 on every Mac, so this one clusters over TCP:")
            out.line("  it works, with more delay between the Macs.")
            return
        }
        if links.rdma == "enabled" {
            out.line("  " + style.ok("✓") + " RDMA is on here. Turn it on on every Mac, then:")
        } else {
            out.line("  RDMA over Thunderbolt 5 lets the Macs exchange data with far less delay. It is turned on in Recovery,")
            out.line("  so shawn does not do it. On each Mac:")
            out.line("    1. Shut the Mac down.")
            out.line("    2. Hold the power button for 10 seconds, until the startup options appear.")
            out.line("    3. Choose Options, to start in Recovery.")
            out.line("    4. Open Terminal from the Utilities menu.")
            out.line("    5. Type rdma_ctl enable and press Return.")
            out.line("    6. Restart. 'rdma_ctl status' then says enabled.")
            out.line("  Then:")
        }
        out.line("  · connect every Mac to every other one with Thunderbolt 5 cables")
        out.line("  · on a Mac Studio, leave the Thunderbolt 5 port next to the Ethernet port free: RDMA does not work on it")
        out.line("  · run the same macOS build on every Mac, beta numbers included")
    }

    /// Why one Mac rarely needs a cluster, and which models are the exception.
    private func singleMacNote() {
        let out = context.out, limit = runtime.machine.gpuLimitBytes
        let sizes = runtime.files.loadSizes()
        out.line("With one Mac, a cluster helps only with a model too large for it. This Mac's GPU can use \(ByteText.short(limit)).")
        out.line("A model that fits runs faster here alone, with 'shawn llm serve', because exo passes data between the Macs for every token.")
        let large = runtime.registry.models.compactMap { entry -> String? in
            let size = entry.hf.flatMap { sizes[$0] }
            if let size, size > limit { return "\(entry.alias) (\(ByteText.short(size)))" }
            if size == nil, entry.isClusterOnly { return entry.alias + (entry.notes.map { " (\($0))" } ?? "") }
            return nil
        }
        if !large.isEmpty {
            out.line(style.muted("Too large for this Mac in the registry: \(large.joined(separator: ", "))."))
        }
    }

    // MARK: status

    func status() async -> Int32 {
        let out = context.out
        let copy = installed
        guard let node = await exo.nodeID() else {
            return fail("status", copy == nil
                ? "exo is not installed. 'shawn llm setup --exo' installs it, and 'shawn llm cluster init' opens it"
                : "exo is not running. 'shawn llm cluster init' opens it")
        }
        guard let cluster = await exo.state() else {
            return fail("status", "exo answered, but not with the state shawn expects. shawn was written for exo 1.0.71")
        }

        var table = TextTable(header: ["MAC", "CHIP", "MEMORY", "MACOS", "THUNDERBOLT", "RDMA"])
        for mac in cluster.nodes {
            table.rows.append([
                mac.label + (mac.id == node ? " (this Mac)" : ""),
                [mac.model, mac.chip].filter { !$0.isEmpty }.joined(separator: ", ").ifEmpty("?"),
                mac.memoryBytes.map(ByteText.memory) ?? "?",
                [mac.osVersion, mac.osBuild.isEmpty ? "" : "(\(mac.osBuild))"].filter { !$0.isEmpty }.joined(separator: " ").ifEmpty("?"),
                mac.thunderboltGbps.map { "\($0) Gb/s" } ?? "?",
                mac.rdmaEnabled.map { $0 ? "on" : "off" } ?? "?",
            ])
        }
        for line in table.lines(paint: { row, column, text in row == nil ? style.muted(text) : (column == 0 ? style.accent(text) : text) }) {
            out.line(line)
        }
        let rdmaLinks = cluster.rdmaLinks.count
        let version = copy?.version.map { "exo \($0) on this Mac · " } ?? ""
        out.line(style.muted(version + "\(LLMText.count(cluster.links.count, "link")) between the Macs, \(rdmaLinks) over RDMA"))
        out.line("")

        if let others = await exo.otherVersions() {
            if !others.isEmpty {
                let reasons = ["older_exo": "an older exo", "wire_version": "another exo version", "build": "another build of exo"]
                for other in others {
                    row(style.bad("✗"), "version", "\(other.addresses.first ?? "a Mac") runs \(reasons[other.reason] ?? "another exo"), so it cannot join")
                }
            }
        } else {
            row(style.muted("·"), "version", "This exo does not list Macs on other versions. Every Mac needs exo \(copy?.version ?? "of the same version"); one on another version stays out of this table")
        }
        for finding in cluster.findings {
            switch finding {
            case .macOSDiffers(let builds):
                let list = builds.keys.sorted().map { "\($0.ifEmpty("unknown")) on \(builds[$0]!.joined(separator: ", "))" }.joined(separator: "; ")
                row(style.warn("!"), "macOS", "The Macs run different builds (\(list)). RDMA needs the same build on all of them, betas included")
            case .noThunderbolt5(let mac, let speed):
                row(style.muted("·"), "Thunderbolt", "\(mac) has " + (speed.map { "\($0) Gb/s, not Thunderbolt 5" } ?? "no Thunderbolt port exo can use") + ", so the cluster cannot use RDMA")
            case .rdmaOff(let mac):
                row(style.muted("·"), "RDMA", "\(mac) has Thunderbolt 5 with RDMA off. 'shawn llm cluster init' on it says how to turn it on")
            case .notFullyConnected(let missing):
                let pairs = missing.map { $0.joined(separator: " and ") }.joined(separator: ", ")
                row(style.muted("·"), "cables", "No RDMA link between \(pairs). RDMA needs a Thunderbolt 5 cable from every Mac to every other one")
            }
        }
        if cluster.canUseRDMA { row(style.ok("✓"), "RDMA", "every Mac can use it") }

        out.line("")
        if cluster.instances.isEmpty {
            out.line(style.muted("No model is loaded. 'shawn llm cluster serve <alias>' loads one."))
        }
        for instance in cluster.instances {
            let name = runtime.registry.model(repository: instance.model)?.alias ?? instance.model
            let names = Dictionary(uniqueKeysWithValues: cluster.nodes.map { ($0.id, $0.label) })
            let over = instance.kind == "MlxJaccl" ? "RDMA" : "TCP"
            let macs = LLMText.count(instance.nodes.count, "Mac")
            if instance.isReady {
                row(style.ok("✓"), name, "ready on \(macs), over \(over), at http://127.0.0.1:\(ExoAPI.port)/v1 as \"\(instance.model)\"")
            } else {
                let states = instance.nodes.map { "\(names[$0] ?? String($0.prefix(8))) \(instance.states[$0]?.lowercased() ?? "waiting")" }.joined(separator: ", ")
                row(instance.failed ? style.bad("✗") : style.muted("·"), name, "\(instance.failed ? "failed" : "loading") on \(macs): \(states)")
            }
        }
        if cluster.nodes.count <= 1 {
            out.line("")
            singleMacNote()
        }
        return ExitCode.ok
    }

    // MARK: serve

    func serve(_ word: String, nodes: Int) async -> Int32 {
        guard let entry = runtime.model(word, command: "cluster serve") else { return ExitCode.failure }
        guard let repository = entry.hf else {
            return fail("serve", "\(entry.alias) has no hf: repository, and exo loads models from Hugging Face. Add one to its entry")
        }
        guard await exo.nodeID() != nil else { return fail("serve", "exo is not running. 'shawn llm cluster init' opens it") }
        guard let cluster = await exo.state() else {
            return fail("serve", "exo answered, but not with the state shawn expects. shawn was written for exo 1.0.71")
        }
        let copies = LLMRuntime.copies(of: entry, in: await runtime.running())
        if let other = copies.first(where: { $0.backend != .exo }) {
            let holds = other.memory.map { " and holds \(ByteText.short($0))" } ?? ""
            return fail("serve", "\(other.backend.displayName) already has \(entry.alias) loaded\(holds). A second copy on exo would take as much memory again. Stop the first one: shawn llm stop \(entry.alias)")
        }
        if let current = copies.first {
            context.out.line(style.ok("✓") + " exo already has \(entry.alias)" + (current.isBusy ? ", still loading. 'shawn llm cluster status' shows how far" : ", ready at \(current.baseURL)"))
            return ExitCode.ok
        }
        guard nodes <= max(cluster.nodes.count, 1) else {
            return fail("serve", "--nodes \(nodes), but the cluster has \(LLMText.count(cluster.nodes.count, "Mac")). 'shawn llm cluster status' lists them")
        }

        // Tensor parallelism pays off over RDMA, and not every model can be split that way.
        let rdma = cluster.canUseRDMA
        var placement = ExoAPI.Placement(model: repository, sharding: rdma ? "Tensor" : "Pipeline", kind: rdma ? "MlxJaccl" : "MlxRing", minNodes: nodes)
        var problem = await exo.check(placement)
        if problem != nil, placement.sharding == "Tensor" {
            placement.sharding = "Pipeline"
            problem = await exo.check(placement)
        }
        if let problem { return fail("serve", "exo cannot place \(entry.alias): \(problem)") }

        let how = "split by \(placement.sharding == "Tensor" ? "tensor" : "layers"), over \(rdma ? "RDMA" : "TCP")"
        let size = runtime.files.loadSizes()[repository].map { " (\(ByteText.short($0)))" } ?? ""
        if dryRun {
            context.out.line("\(LLMText.dryRun) would ask exo to load \(entry.alias), \(repository), on at least \(LLMText.count(nodes, "Mac")), \(how)")
            context.out.line(style.muted("  exo would download\(size) to each Mac that does not have it"))
            return ExitCode.ok
        }
        if let problem = await exo.place(placement) { return fail("serve", "exo did not take \(entry.alias): \(problem)") }
        try? runtime.record(ServedModel(alias: entry.alias, backend: ModelBackend.exo.rawValue, model: repository, apiModel: repository,
                                        context: entry.context, maxOutput: entry.maxOutput, port: ExoAPI.port, pid: nil,
                                        startedAt: context.services.clock.now()), alias: entry.alias, backend: .exo)
        context.out.line(style.ok("✓") + " exo is loading \(entry.alias), \(how)")
        context.out.line(style.muted("  It first downloads\(size) to each Mac that does not have it. 'shawn llm cluster status' and \(ExoAPI.dashboard) show how far it is."))
        context.out.line(style.muted("  Once it is ready: shawn llm use \(entry.alias)"))
        return ExitCode.ok
    }
}

private extension String {
    func ifEmpty(_ other: String) -> String { isEmpty ? other : self }
}
