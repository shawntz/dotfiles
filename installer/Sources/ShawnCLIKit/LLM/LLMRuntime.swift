import Foundation
import ShawnCore
import ShawnLLM

/// A model `shawn llm serve` started, as `~/.shawn/llm/state.json` records it.
struct ServedModel: Codable, Equatable, Sendable {
    var alias: String
    var backend: String
    /// What the backend calls the model: a Hugging Face repository, or a key in LM Studio.
    var model: String
    /// What to put in `model` of a request.
    var apiModel: String
    var context: Int
    var maxOutput: Int
    var port: Int
    /// The server's process. Nil for LM Studio, which shawn does not run itself.
    var pid: Int32?
    var startedAt: Date
    /// LM Studio's API server was off, so stopping the last model turns it off again.
    var startedServer = false
}

/// `~/.shawn/llm/`: what is being served, server logs and cached sizes.
struct LLMFiles {
    let directory: URL

    init(environment: SystemEnvironment) {
        directory = environment.stateDirectory.appendingPathComponent("llm")
    }

    var state: URL { directory.appendingPathComponent("state.json") }
    var sizes: URL { directory.appendingPathComponent("sizes.json") }
    var bench: URL { directory.appendingPathComponent("bench.jsonl") }
    func log(_ alias: String) -> URL { directory.appendingPathComponent("logs/\(alias).log") }

    private struct State: Codable { var served: [ServedModel] }

    /// Empty when the file is missing or unreadable: it only adds detail to what is found running.
    func loadServed() -> [ServedModel] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = FileManager.default.contents(atPath: state.path) else { return [] }
        return (try? decoder.decode(State.self, from: data))?.served ?? []
    }

    func saveServed(_ served: [ServedModel]) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        try write(try encoder.encode(State(served: served)), to: state)
    }

    func loadSizes() -> [String: Int64] {
        FileManager.default.contents(atPath: sizes.path).flatMap { try? JSONDecoder().decode([String: Int64].self, from: $0) } ?? [:]
    }

    func saveSizes(_ values: [String: Int64]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        // Only a cache: without it, the next list asks Hugging Face again.
        if let data = try? encoder.encode(values) { try? write(data, to: sizes) }
    }

    private func write(_ data: Data, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
    }
}

/// A model some server on this Mac has in memory, whoever started it.
struct RunningModel: Equatable, Sendable {
    var backend: ModelBackend
    /// The registry's name for it, when it has one.
    var alias: String?
    /// What the backend calls the model.
    var model: String
    /// What to put in `model` of a request.
    var apiModel: String
    /// Nil when the backend does not say.
    var context: Int?
    var port: Int
    /// False for a model LM Studio has loaded while its API server is off.
    var isReachable = true
    var pid: Int32?
    var memory: Int64?
    var isBusy = false
    /// Set when `shawn llm serve` started it.
    var served: ServedModel?
    /// exo's id for it, which unloading it takes.
    var exoInstance: String?

    var name: String { alias ?? model }
    var baseURL: String { "http://127.0.0.1:\(port)/v1" }
}

/// Everything the `shawn llm` commands share: the registry, this Mac, and what is running on it.
struct LLMRuntime {
    let context: CLIContext
    let registry: ModelRegistry
    let machine: MachineProfile
    let cache: HubCache
    let files: LLMFiles
    let lmstudio: LMStudio

    init(context: CLIContext) {
        self.context = context
        registry = ModelRegistry.load(configRoot: context.configLocation()?.url, environment: context.environment)
        machine = context.services.machine()
        cache = HubCache(environment: context.environment)
        files = LLMFiles(environment: context.environment)
        lmstudio = LMStudio(context: context)
    }

    /// Prints what is wrong with the model files. The entries without mistakes still work.
    func reportIssues() {
        for issue in registry.issues { context.warn(issue.description) }
    }

    /// The entry for `alias`, or a message with the closest name.
    func model(_ alias: String, command: String) -> ModelEntry? {
        if let model = registry.model(alias) { return model }
        let hint = Suggest.closest(to: alias, in: registry.models.map(\.alias)).map { ". Did you mean '\($0)'?" } ?? ""
        context.fail("shawn llm \(command): there is no model called '\(alias)'\(hint) ('shawn llm list' shows them all)")
        return nil
    }

    // MARK: What is running

    /// The running model `word` names, or the only one that can be reached. Prints why there is none.
    func reachableModel(_ word: String?, command: String) async -> RunningModel? {
        let running = await running()
        let found: RunningModel
        if let word {
            let alias = registry.model(word)?.alias ?? word
            guard let match = running.first(where: { $0.alias == alias || $0.model == word || $0.apiModel == word }) else {
                context.fail("shawn llm \(command): \(word) is not running. Start it with: shawn llm serve \(alias)")
                return nil
            }
            found = match
        } else {
            let reachable = running.filter(\.isReachable)
            guard reachable.count == 1, let only = reachable.first else {
                context.fail(reachable.isEmpty
                    ? "shawn llm \(command): no model is running where it can be reached. Start one with: shawn llm serve <alias>"
                    : "shawn llm \(command): \(reachable.count) models are running (\(reachable.map(\.name).joined(separator: ", "))). Name one")
                return nil
            }
            found = only
        }
        guard found.isReachable else {
            context.fail("shawn llm \(command): LM Studio's server is off, so nothing can reach \(found.name). 'shawn llm serve \(found.name)' turns it on")
            return nil
        }
        guard !(found.backend == .exo && found.isBusy) else {
            context.fail("shawn llm \(command): exo is still loading \(found.name). 'shawn llm cluster status' shows how far it is")
            return nil
        }
        return found
    }

    func running() async -> [RunningModel] {
        let processes = await context.processes.all()
        let served = files.loadServed()
        return mlxServers(processes, served: served) + (await lmstudio.loaded(processes, registry: registry, served: served))
            + (await exoModels(served: served))
    }

    /// What exo has loaded. It is asked only when something listens on its port, so that no other command waits for it.
    private func exoModels(served: [ServedModel]) async -> [RunningModel] {
        guard context.processes.isListening(port: ExoAPI.port), let cluster = await ExoAPI(http: context.services.localHTTP).state() else { return [] }
        return cluster.instances.map { instance in
            let record = served.first { $0.backend == ModelBackend.exo.rawValue && $0.model == instance.model }
            return RunningModel(backend: .exo, alias: record?.alias ?? registry.model(repository: instance.model)?.alias, model: instance.model,
                                apiModel: instance.model, context: instance.contextLength ?? record?.context, port: ExoAPI.port,
                                isBusy: !instance.isReady, served: record, exoInstance: instance.id)
        }
    }

    private func mlxServers(_ processes: [ProcessEntry], served: [ServedModel]) -> [RunningModel] {
        processes.compactMap { process in
            guard let arguments = MLXServer.arguments(of: process.command), let model = MLXServer.value("--model", in: arguments) else { return nil }
            let port = MLXServer.value("--port", in: arguments).flatMap(Int.init) ?? ModelBackend.mlx.defaultPort
            let record = served.first { $0.backend == ModelBackend.mlx.rawValue && $0.pid == process.pid && $0.model == model }
            return RunningModel(backend: .mlx, alias: record?.alias ?? registry.model(repository: model)?.alias, model: model,
                                apiModel: MLXServer.apiModel, context: record?.context, port: port, pid: process.pid,
                                memory: context.processes.memory(of: process.pid), served: record)
        }
    }

    /// The running copies of one registry entry, on any backend.
    static func copies(of entry: ModelEntry, in running: [RunningModel]) -> [RunningModel] {
        running.filter { copy in
            copy.alias == entry.alias || entry.name(for: copy.backend)?.lowercased() == copy.model.lowercased()
        }
    }

    /// Adds, replaces or (with nil) removes one alias in the state file.
    func record(_ served: ServedModel?, alias: String, backend: ModelBackend) throws {
        var all = files.loadServed().filter { !($0.alias == alias && $0.backend == backend.rawValue) }
        if let served { all.append(served) }
        try files.saveServed(all)
    }

    // MARK: What is on disk

    struct OnDisk: Equatable {
        var sizeBytes: Int64
        var shape: ModelShape?
        var isComplete = true
    }

    /// The model as `backend` would load it, or nil when it is not downloaded there.
    func onDisk(_ entry: ModelEntry, backend: ModelBackend, studioModels: [LMStudio.Model]) -> OnDisk? {
        switch backend {
        case .mlx, .exo:
            return entry.hf.flatMap(cache.model).map { OnDisk(sizeBytes: $0.sizeBytes, shape: $0.shape, isComplete: $0.isComplete) }
        case .lmstudio:
            guard let key = entry.lmstudio, let model = studioModels.first(where: { $0.modelKey.lowercased() == key.lowercased() }) else { return nil }
            var shape = entry.hf.flatMap { ModelFolder.read(lmstudio.modelsDirectory.appendingPathComponent($0)) }?.shape
            // LM Studio's own maximum is the one its loader enforces.
            if let most = model.maxContextLength {
                if shape != nil { shape?.maxContext = most } else { shape = nil }
            }
            return OnDisk(sizeBytes: model.sizeBytes ?? 0, shape: shape)
        }
    }

    // MARK: Talking to a server

    enum Readiness: Equatable {
        case ready
        case failed(String)
        case timedOut
    }

    /// Asks for a one-token reply and waits for it: the only proof that the model is loaded. mlx_lm.server answers its
    /// health check while it is still loading.
    func proveReady(baseURL: String, apiModel: String, timeout: TimeInterval) async -> Readiness {
        guard let url = URL(string: baseURL + "/chat/completions") else { return .failed("'\(baseURL)' is not an address") }
        let body: [String: Any] = ["model": apiModel, "max_tokens": 1, "messages": [["role": "user", "content": "Hi"]]]
        guard let (status, data) = await context.services.localHTTP.post(url, json: body, timeout: timeout) else { return .timedOut }
        if status == 200 { return .ready }
        return .failed(Self.message(in: data) ?? "it answered with status \(status)")
    }

    /// The text of an error answer: `{"error": "…"}` or `{"error": {"message": "…"}}`.
    static func message(in data: Data) -> String? {
        let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        let error = object?["error"]
        return (error as? String) ?? ((error as? [String: Any])?["message"] as? String)
    }
}

/// The parts of mlx-lm's server `shawn` relies on.
enum MLXServer {
    static let program = "mlx_lm.server"
    /// Always the model the server was started with. Any other name makes it load that model as well.
    static let apiModel = "default_model"

    /// The arguments of a running server, or nil when `command` is something else.
    static func arguments(of command: String) -> [String]? {
        let words = command.split(separator: " ").map(String.init)
        // `python /path/mlx_lm.server …`, `python -m mlx_lm.server …`, `python -m mlx_lm server …` or `mlx_lm server …`.
        for index in words.indices.prefix(4) {
            let name = (words[index] as NSString).lastPathComponent
            if name == program { return Array(words[(index + 1)...]) }
            if name == "mlx_lm", index + 1 < words.count, words[index + 1] == "server" { return Array(words[(index + 2)...]) }
        }
        return nil
    }

    static func value(_ flag: String, in arguments: [String]) -> String? {
        if let index = arguments.firstIndex(of: flag), index + 1 < arguments.count { return arguments[index + 1] }
        return arguments.first { $0.hasPrefix(flag + "=") }.map { String($0.dropFirst(flag.count + 1)) }
    }
}

/// LM Studio, through its `lms` command.
struct LMStudio {
    let context: CLIContext

    /// One entry of `lms ls --json`, and, with the last three fields, of `lms ps --json`.
    struct Model: Decodable, Equatable {
        var type: String?
        var modelKey: String
        var sizeBytes: Int64?
        var maxContextLength: Int?
        var identifier: String?
        var contextLength: Int?
        var status: String?
    }

    struct Server: Decodable, Equatable {
        var running: Bool
        var port: Int?
    }

    private var home: URL { context.environment.home.appendingPathComponent(".lmstudio") }
    var modelsDirectory: URL { home.appendingPathComponent("models") }
    var app: URL { context.environment.applicationsDirectory.appendingPathComponent("LM Studio.app") }

    /// `lms` on the PATH, where LM Studio puts it the first time it opens, or inside the app.
    var tool: String? {
        let candidates = [home.appendingPathComponent("bin/lms").path, app.appendingPathComponent("Contents/Resources/app/.webpack/lms").path]
        return ToolLocator.find("lms", environment: context.environment) ?? candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    func request(_ arguments: [String], timeout: TimeInterval = 30) -> ProcessRequest? {
        tool.map { ProcessRequest($0, arguments, environment: context.childEnvironment(), timeout: timeout) }
    }

    func run(_ arguments: [String], timeout: TimeInterval = 30) async -> ProcessResult {
        guard let request = request(arguments, timeout: timeout) else {
            return ProcessResult(exitCode: ExitCode.notFound, stdout: "", stderr: "", launchError: "lms is not installed")
        }
        return await context.launcher.capture(request)
    }

    private func decode<Value: Decodable>(_ type: Value.Type, _ arguments: [String]) async -> Value? {
        let result = await run(arguments)
        return result.succeeded ? try? JSONDecoder().decode(type, from: Data(result.stdout.utf8)) : nil
    }

    /// The app or its background service. Asking `lms` anything while neither runs can start one, so this comes first.
    static func isRunning(_ processes: [ProcessEntry]) -> Bool { !hosts(processes).isEmpty }

    private static func hosts(_ processes: [ProcessEntry]) -> [ProcessEntry] {
        processes.filter { process in
            process.command.hasSuffix("/LM Studio.app/Contents/MacOS/LM Studio") || process.command.contains("/LM Studio.app/Contents/MacOS/LM Studio -")
                || (process.command.split(separator: " ").first.map { ($0 as NSString).lastPathComponent == "llmster" } ?? false)
        }
    }

    /// Nil when LM Studio cannot say.
    func downloaded() async -> [Model]? {
        await decode([Model].self, ["ls", "--json"])?.filter { $0.type != "embedding" }
    }

    func server() async -> Server? {
        await decode(Server.self, ["server", "status", "--json"])
    }

    /// The language models in memory.
    func loaded(_ processes: [ProcessEntry], registry: ModelRegistry, served: [ServedModel]) async -> [RunningModel] {
        guard tool != nil, Self.isRunning(processes) else { return [] }
        guard let models = await decode([Model].self, ["ps", "--json"])?.filter({ $0.type != "embedding" }), !models.isEmpty else { return [] }
        let server = await server()
        let memory = workerMemory(processes)
        return models.map { model in
            let identifier = model.identifier ?? model.modelKey
            let record = served.first { $0.backend == ModelBackend.lmstudio.rawValue && $0.apiModel == identifier }
            let alias = record?.alias ?? registry.models.first { $0.lmstudio?.lowercased() == model.modelKey.lowercased() }?.alias
            return RunningModel(backend: .lmstudio, alias: alias, model: model.modelKey, apiModel: identifier, context: model.contextLength,
                                port: server?.port ?? ModelBackend.lmstudio.defaultPort, isReachable: server?.running ?? false,
                                // One number for all of them: LM Studio does not say which process holds which model.
                                memory: models.count == 1 ? memory : model.sizeBytes,
                                isBusy: model.status.map { $0 != "idle" } ?? false, served: record)
        }
    }

    /// What the processes that run the models take. They are children of LM Studio, started from its own copy of node.
    private func workerMemory(_ processes: [ProcessEntry]) -> Int64? {
        let hosts = Set(Self.hosts(processes).map(\.pid))
        let node = home.appendingPathComponent(".internal/utils/node").path
        let workers = processes.filter { hosts.contains($0.parent) && $0.command.hasPrefix(node) }
        let sizes = workers.compactMap { context.processes.memory(of: $0.pid) }
        return sizes.isEmpty ? nil : sizes.reduce(0, +)
    }
}
