import ActionsPackages
import Darwin
import Foundation
import ShawnCore
import ShawnLLM
import XCTest
@testable import ShawnCLIKit

// MARK: - Fakes

/// Processes that exist only in the test. A signal ends one.
final class FakeProcesses: ProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [ProcessEntry] = []
    private var sizes: [Int32: Int64] = [:]
    private var signals: [String] = []
    var listening: Set<Int> = []

    func add(_ pid: Int32, _ command: String, parent: Int32 = 1, memory: Int64? = nil) {
        lock.withLock {
            entries.append(ProcessEntry(pid: pid, parent: parent, command: command))
            sizes[pid] = memory
        }
    }

    var sent: [String] { lock.withLock { signals } }

    func all() async -> [ProcessEntry] { lock.withLock { entries } }
    func memory(of pid: Int32) -> Int64? { lock.withLock { sizes[pid] } }
    func isRunning(_ pid: Int32) -> Bool { lock.withLock { entries.contains { $0.pid == pid } } }
    func isListening(port: Int) -> Bool { lock.withLock { listening.contains(port) } }

    func signal(_ pid: Int32, _ number: Int32) -> Bool {
        lock.withLock {
            signals.append("\(number == SIGTERM ? "TERM" : String(number)) \(pid)")
            let found = entries.contains { $0.pid == pid }
            entries.removeAll { $0.pid == pid }
            return found
        }
    }
}

/// A local server that answers from a table: port and path, such as `8080/health`, to status and body. Another Mac
/// is its name and the path, such as `studio.tail1234.ts.net/llm/_models.json`. Missing paths get no answer at all.
final class FakeLocalHTTP: LocalHTTP, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [String: (Int, String)] = [:]
    private var log: [String] = []

    func answer(_ path: String, status: Int = 200, _ body: String = "{}") {
        lock.withLock { answers[path] = (status, body) }
    }

    var requests: [String] { lock.withLock { log } }

    private var streams: [String: [[StreamedLine]]] = [:]

    /// Streamed answers for `path`, one per request in order; the last one repeats.
    func stream(_ path: String, _ answers: [[StreamedLine]]) {
        lock.withLock { streams[path] = answers }
    }

    private static func key(_ url: URL) -> String {
        let host = url.host ?? ""
        return host == "127.0.0.1" || host == "localhost" ? "\(url.port ?? 0)\(url.path)" : host + url.path
    }

    func stream(_ url: URL, body: Data, timeout: TimeInterval) async -> (status: Int, lines: [StreamedLine])? {
        let key = Self.key(url)
        return lock.withLock {
            log.append("STREAM \(key) " + String(decoding: body, as: UTF8.self))
            guard var queue = streams[key], let first = queue.first else { return nil }
            if queue.count > 1 { queue.removeFirst(); streams[key] = queue }
            return (200, first)
        }
    }

    func send(_ method: String, _ url: URL, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        let key = Self.key(url)
        let answer: (Int, String)? = lock.withLock {
            log.append("\(method) \(key)" + (url.query.map { "?" + $0 } ?? "") + (body.map { " " + String(decoding: $0, as: UTF8.self) } ?? ""))
            return answers[key]
        }
        return answer.map { ($0.0, Data($0.1.utf8)) }
    }
}

struct FakeCatalog: ModelCatalog {
    var sizes: [String: Int64] = [:]
    var shapes: [String: ModelShape] = [:]
    var support: MLXSupport?

    func models(matching query: String) async throws -> [HubModel] { [] }
    func size(of repository: String) async throws -> Int64 {
        guard let size = sizes[repository] else { throw CatalogError("there is no \(repository) on Hugging Face") }
        return size
    }
    func shape(of repository: String) async throws -> ModelShape? { shapes[repository] }
    func supportedModels() async -> MLXSupport? { support }
}

// MARK: - Tests

final class LLMTests: XCTestCase {
    private static let gigabyte: Int64 = 1_000_000_000
    /// 1 KiB of context per token, so 131,072 tokens take 134 MB.
    private let shapeConfig = #"{"model_type":"qwen3","num_hidden_layers":1,"num_attention_heads":1,"num_key_value_heads":1,"head_dim":256,"max_position_embeddings":262144}"#
    private let registry = """
    defaults:
      context: 131072
      max_output: 8192
    models:
      small:
        hf: mlx-community/Small-4bit
        tags: [small]
      studio:
        backend: lmstudio
        lmstudio: google/small
        hf: mlx-community/Small-4bit
      big:
        hf: mlx-community/Big-4bit
        notes: too big for a laptop
      cluster:
        backend: exo
        hf: mlx-community/Huge
        tags: [cluster-only]
    """

    private struct Setup {
        let harness: Harness
        let processes: FakeProcesses
        let http: FakeLocalHTTP
        var out: String { harness.out.plain }
        var err: String { harness.err.plain }
        var home: URL { harness.sandbox.home }
        var calls: [String] { harness.launcher.requests.map(\.displayString) }

        func file(_ path: String) -> String? { try? String(contentsOf: home.appendingPathComponent(path), encoding: .utf8) }

        func served() -> [ServedModel] { LLMFiles(environment: harness.context.environment).loadServed() }

        func run(_ arguments: [String]) async -> Int32 { await harness.run(["--no-update", "llm"] + arguments) }

        /// Runs `shawn llm …` and returns only what this run printed.
        func fresh(_ arguments: [String]) async -> (code: Int32, out: String, err: String) {
            let out = harness.out.plain.count, err = harness.err.plain.count
            let code = await run(arguments)
            return (code, String(harness.out.plain.dropFirst(out)), String(harness.err.plain.dropFirst(err)))
        }
    }

    /// The fake kinds, and the real script kind, which `setup` installs Pi with. Only dry runs reach it here.
    private static var kinds: ActionRegistry {
        var registry = FakeKinds.registry()
        for descriptor in PackageActions.descriptors where descriptor.kind == "script" { registry.register(descriptor) }
        return registry
    }

    private func makeSetup(gpuLimit: Int64 = 48 * gigabyte, catalog: FakeCatalog = FakeCatalog(), local: String? = nil, mlx: Bool = true) -> Setup {
        let sandbox = Sandbox()
        let root = makeConfig(in: sandbox.directory, steps: [:])
        sandbox.directory.write("config/llm/models.yaml", registry)
        if let local { sandbox.directory.write("home/.config/shawn/llm.yaml", local) }
        if mlx { sandbox.shim("mlx_lm.server", "exit 0") }
        let processes = FakeProcesses(), http = FakeLocalHTTP()
        let machine = MachineProfile(chip: "Apple M3 Ultra", model: "Mac15,14", memoryBytes: 64 << 30, gpuLimitBytes: gpuLimit)
        let harness = Harness(sandbox: sandbox, registry: Self.kinds, config: root) {
            $0.processes = processes
            $0.localHTTP = http
            $0.modelCatalog = catalog
            $0.machine = { machine }
        }
        return Setup(harness: harness, processes: processes, http: http)
    }

    /// Puts a model in the sandbox's Hugging Face cache the way `hf` leaves it.
    private func download(_ repository: String, weights: Int, in setup: Setup, complete: Bool = true) {
        let directory = setup.harness.sandbox.directory
        let folder = "home/.cache/huggingface/hub/models--" + repository.replacingOccurrences(of: "/", with: "--")
        directory.write("\(folder)/refs/main", "r1")
        var files = ["config.json": shapeConfig, "model.safetensors.index.json": #"{"weight_map":{"a":"model.safetensors"}}"#]
        if complete { files["model.safetensors"] = "" }
        for (name, text) in files {
            let blob = directory.write("home/.cache/huggingface/hub/blobs/\(repository.hashValue)-\(name)", text)
            // A sparse file: as large as the weights, without writing them.
            if name == "model.safetensors" { truncate(blob.path, off_t(weights)) }
            let link = directory.url.appendingPathComponent("\(folder)/snapshots/r1/\(name)")
            try! FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: blob)
        }
    }

    /// The server comes up when it is started: `ps` shows it, and it answers.
    private func serverComesUp(_ setup: Setup, pid: Int32 = 4242, memory: Int64 = 3 * gigabyte, answers: Bool = true) {
        setup.harness.launcher.startResult = .success(pid)
        setup.harness.launcher.onStart = { [processes = setup.processes] request, _ in
            processes.add(pid, "/opt/homebrew/Cellar/mlx-lm/0.32.2/libexec/bin/python \(request.executable) " + request.arguments.joined(separator: " "), memory: memory)
        }
        setup.http.answer("8080/health", "{\"status\": \"ok\"}")
        if answers { setup.http.answer("8080/v1/chat/completions") }
    }

    private func studioIsOpen(_ setup: Setup, loaded: String = "[]", server: String = #"{"running":false,"port":1234}"#) {
        setup.harness.sandbox.shim("lms", "exit 0")
        setup.processes.add(500, "/Applications/LM Studio.app/Contents/MacOS/LM Studio")
        setup.harness.launcher.respond("lms ls --json", stdout: #"[{"type":"llm","modelKey":"google/small","sizeBytes":5000000000,"maxContextLength":131072}]"#)
        setup.harness.launcher.respond("lms ps --json", stdout: loaded)
        setup.harness.launcher.respond("lms server status --json", stdout: server)
    }

    // MARK: list

    func testListShowsWhatIsDownloadedAndWhatFits() async {
        let setup = makeSetup(gpuLimit: 10 * Self.gigabyte, catalog: FakeCatalog(sizes: ["mlx-community/Small-4bit": 3200, "mlx-community/Big-4bit": 40 * Self.gigabyte,
                                                                                     "mlx-community/Huge": 600 * Self.gigabyte]))
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        let code = await setup.run(["list"])
        XCTAssertEqual(code, 0, setup.err)
        // LM Studio is not open, so it has nothing, and a model with no config.json on disk keeps the registry's context.
        XCTAssertEqual(setup.out, """
        MODEL     BACKEND    SIZE      CONTEXT   DOWNLOADED   FIT               ABOUT
        small     mlx        3 KB      131,072   yes          fits              small
        studio    lmstudio   3 KB      131,072   no           fits
        big       mlx        40.0 GB   131,072   no           too big           too big for a laptop
        cluster   exo        600 GB    131,072   no           needs a cluster   cluster-only

        This Mac: Apple M3 Ultra, 64 GB of memory, of which the GPU can use 10.0 GB

        """)
        XCTAssertEqual(setup.file(".shawn/llm/sizes.json"), "{\n  \"mlx-community/Big-4bit\" : 40000000000,\n  \"mlx-community/Huge\" : 600000000000,\n  \"mlx-community/Small-4bit\" : 3200\n}",
                       "asked once, then remembered")
    }

    func testListNamesIsForCompletion() async {
        let setup = makeSetup(local: "models:\n  mine:\n    hf: mlx-community/Mine-4bit\n")
        let code = await setup.run(["list", "--names"])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(setup.out, "small\nstudio\nbig\ncluster\nmine\n")
    }

    // MARK: serve

    func testServeStartsTheServerAndWaitsForAReply() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        let code = await setup.run(["serve", "small"])
        XCTAssertEqual(code, 0, setup.err)

        let start = setup.harness.launcher.requests.last
        XCTAssertEqual(start?.executable, setup.harness.sandbox.bin.appendingPathComponent("mlx_lm.server").path)
        XCTAssertEqual(start?.arguments, ["--model", "mlx-community/Small-4bit", "--host", "127.0.0.1", "--port", "8080", "--max-tokens", "8192",
                                          "--prompt-cache-bytes", "1000000000", "--prompt-concurrency", "1", "--decode-concurrency", "1",
                                          "--prefill-step-size", "512", "--allowed-origins", "http://127.0.0.1:8080"])
        XCTAssertEqual(start?.environment["HF_HUB_OFFLINE"], "1", "a request for another model must not download it")
        XCTAssertEqual(setup.http.requests.last, #"POST 8080/v1/chat/completions {"max_tokens":1,"messages":[{"content":"Hi","role":"user"}],"model":"default_model"}"#)
        XCTAssertEqual(setup.out, """
        loading small (3 KB) in mlx_lm.server…
        ✓ small is ready on http://127.0.0.1:8080/v1
          model "default_model" · 131,072 tokens of context · mlx_lm.server · PID 4242

        """)
        XCTAssertEqual(setup.served().map(\.alias), ["small"])
        XCTAssertEqual(setup.served().first?.pid, 4242)
        XCTAssertEqual(setup.served().first?.context, 131_072)
    }

    func testServingAgainChangesNothing() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        _ = await setup.run(["serve", "small"])
        let starts = setup.harness.events.all.filter { $0.hasPrefix("start: ") }.count
        let code = await setup.run(["serve", "small"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.harness.events.all.filter { $0.hasPrefix("start: ") }.count, starts)
        XCTAssertTrue(setup.out.contains("· small was already running\n"), setup.out)
    }

    func testServeRefusesASecondCopyInAnotherBackend() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        setup.processes.add(77, "python /opt/homebrew/bin/mlx_lm.server --model mlx-community/Small-4bit --port 8080", memory: 3 * Self.gigabyte)
        studioIsOpen(setup)
        let code = await setup.run(["serve", "studio"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm serve: mlx_lm.server already has studio loaded and holds 3.0 GB. A second copy in LM Studio would take as much memory again. Stop the first one: shawn llm stop studio\n")
        XCTAssertFalse(setup.calls.contains { $0.contains("lms load") })
    }

    func testServeNeedsTheModelOnDisk() async {
        let setup = makeSetup()
        var code = await setup.run(["serve", "small"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm serve: small is not downloaded. Get it with 'shawn llm pull small'\n")

        let partial = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: partial, complete: false)
        code = await partial.run(["serve", "small"])
        XCTAssertEqual(partial.err, "✗ shawn llm serve: the download of small is not complete. Finish it with 'shawn llm pull small'\n")
    }

    func testServeLowersTheContextToFitAndRefusesWhatCannotFit() async {
        // 1 KiB per token: 131,072 tokens take 134 MB, so with 1.2 GB for the GPU only 32,768 fit next to the weights.
        let setup = makeSetup(gpuLimit: 1_200_000_000)
        download("mlx-community/Small-4bit", weights: 150_000_000, in: setup)
        var code = await setup.run(["serve", "small", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.err, "✦ context: 32,768 tokens instead of 131,072, to fit in memory (--ctx overrides this)\n")

        let tight = makeSetup(gpuLimit: 1_100_000_000)
        download("mlx-community/Small-4bit", weights: 150_000_000, in: tight)
        code = await tight.run(["serve", "small"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(tight.err, "✗ shawn llm serve: small probably does not fit: it needs about 1.2 GB, the GPU can use 1.1 GB. --force starts it anyway\n")
        XCTAssertTrue(tight.served().isEmpty)

        let forced = makeSetup(gpuLimit: 1_100_000_000)
        download("mlx-community/Small-4bit", weights: 150_000_000, in: forced)
        code = await forced.run(["serve", "small", "--force", "--dry-run"])
        XCTAssertEqual(code, 0, forced.err)
        XCTAssertTrue(forced.err.hasPrefix("! small probably does not fit: it needs about 1.2 GB"), forced.err)
    }

    func testAnExplicitContextIsKeptUpToTheModelsMaximum() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        let code = await setup.run(["serve", "small", "--ctx", "1,000,000", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.err, "! small was made for 262,144 tokens of context, so it gets that instead of 1,000,000\n")
        XCTAssertTrue(setup.out.contains("record small with 262,144 tokens of context"), setup.out)
    }

    func testADryRunStartsAndWritesNothing() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        let code = await setup.run(["serve", "small", "--port", "9090", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.out, """
        [dry-run] would run mlx_lm.server --model mlx-community/Small-4bit --host 127.0.0.1 --port 9090 --max-tokens 8192 --prompt-cache-bytes 1000000000 --prompt-concurrency 1 --decode-concurrency 1 --prefill-step-size 512 --allowed-origins http://127.0.0.1:9090
        [dry-run] would wait for a reply, then record small with 131,072 tokens of context in ~/.shawn/llm/state.json
        [dry-run] would log to ~/.shawn/llm/logs/small.log

        """)
        XCTAssertFalse(setup.harness.events.all.contains { $0.hasPrefix("start: ") })
        XCTAssertNil(setup.file(".shawn/llm/state.json"))
    }

    func testAServerThatEndsWhileLoadingIsReportedWithItsLog() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        setup.harness.launcher.startResult = .success(4242)
        setup.harness.launcher.onStart = { _, log in
            try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data("Loading\nValueError: Model type qwen9 not supported.\n".utf8).write(to: log)
        }
        let code = await setup.run(["serve", "small"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, """
        ✗ shawn llm serve: small did not start: the server ended before it was ready
          Loading
          ValueError: Model type qwen9 not supported.
        the whole log: ~/.shawn/llm/logs/small.log

        """)
        XCTAssertTrue(setup.served().isEmpty, "nothing is left in the state file")
    }

    func testServeRefusesAPortSomethingElseUses() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        setup.processes.listening = [8080]
        let code = await setup.run(["serve", "small"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm serve: another program is using port 8080. Pick another one with --port\n")
    }

    func testServeChecksItsArguments() async {
        let setup = makeSetup()
        var code = await setup.run(["serve", "smal"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm serve: there is no model called 'smal'. Did you mean 'small'? ('shawn llm list' shows them all)\n")
        code = await setup.run(["serve", "small", "--ctx", "lots"])
        XCTAssertEqual(code, ExitCode.usage)
        code = await setup.run(["serve", "cluster"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertTrue(setup.err.hasSuffix("✗ shawn llm serve: cluster runs on exo. 'shawn llm cluster serve cluster' loads it\n"), setup.err)
        code = await setup.run(["serve", "small", "--backend", "lmstudio"])
        XCTAssertTrue(setup.err.hasSuffix("✗ shawn llm serve: small has no name for LM Studio. Add lmstudio: <its key from 'lms ls'> to its entry\n"), setup.err)
    }

    func testLMStudioLoadsWithAnExplicitContextAndItsServerOn() async {
        let setup = makeSetup()
        studioIsOpen(setup, loaded: #"[{"type":"llm","modelKey":"google/small","identifier":"google/small","contextLength":4096,"status":"idle"}]"#)
        setup.http.answer("1234/v1/chat/completions")
        let code = await setup.run(["serve", "studio", "--ctx", "32768"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.calls.filter { !$0.hasSuffix("--json") }, [
            "lms server start --port 1234",
            "lms unload google/small",
            "lms load google/small --context-length 32768 --identifier studio -y",
        ])
        XCTAssertEqual(setup.err, "✦ studio is loaded with 4,096 tokens of context, so LM Studio loads it again\n")
        XCTAssertEqual(setup.served().first?.apiModel, "studio")
        XCTAssertEqual(setup.served().first?.startedServer, true)
    }

    func testLMStudioIsNotReloadedWhileItAnswersSomebody() async {
        let setup = makeSetup()
        studioIsOpen(setup, loaded: #"[{"type":"llm","modelKey":"google/small","identifier":"google/small","contextLength":4096,"status":"generating"}]"#,
                     server: #"{"running":true,"port":1234}"#)
        let code = await setup.run(["serve", "studio", "--ctx", "32768"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm serve: LM Studio is answering a request with studio right now, and changing its context length means loading it again. Try once it is done\n")
        XCTAssertFalse(setup.calls.contains { $0.contains(" unload ") })
    }

    // MARK: stop and status

    func testStopEndsWhatShawnStartedAndLeavesTheRest() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        _ = await setup.run(["serve", "small"])
        studioIsOpen(setup, loaded: #"[{"type":"llm","modelKey":"google/other","identifier":"google/other","contextLength":8192,"status":"idle"}]"#)

        var code = await setup.run(["stop", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertTrue(setup.out.hasSuffix("[dry-run] would end PID 4242 (small on port 8080), which frees 3.0 GB\n"), setup.out)
        XCTAssertTrue(setup.processes.sent.isEmpty)

        code = await setup.run(["stop"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.processes.sent, ["TERM 4242"])
        XCTAssertTrue(setup.out.hasSuffix("✓ stopped small (mlx_lm.server), which frees 3.0 GB\n"), setup.out)
        XCTAssertTrue(setup.served().isEmpty)
        XCTAssertFalse(setup.calls.contains { $0.contains(" unload") }, "the model shawn did not load stays")

        code = await setup.run(["stop"])
        XCTAssertEqual(code, ExitCode.usage)
        XCTAssertTrue(setup.err.hasSuffix("✗ shawn llm stop: shawn did not start what is running (google/other). To stop it anyway, name it\n"), setup.err)
    }

    func testStoppingTheLastLMStudioModelTurnsItsServerOffWhenShawnTurnedItOn() async {
        let setup = makeSetup()
        studioIsOpen(setup)
        setup.http.answer("1234/v1/chat/completions")
        _ = await setup.run(["serve", "studio"])
        studioIsOpen(setup, loaded: #"[{"type":"llm","modelKey":"google/small","identifier":"studio","contextLength":131072,"status":"idle"}]"#,
                     server: #"{"running":true,"port":1234}"#)
        let calls = setup.calls.count
        let code = await setup.run(["stop", "--all"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.calls.dropFirst(calls).filter { !$0.hasSuffix("--json") }, ["lms unload studio", "lms server stop"])
        XCTAssertTrue(setup.out.hasSuffix("✓ stopped studio (LM Studio)\n✓ turned LM Studio's server off\n"), setup.out)
    }

    func testStoppingLeavesLMStudiosServerOnWhenItWasOnBefore() async {
        let setup = makeSetup()
        studioIsOpen(setup, server: #"{"running":true,"port":1234}"#)
        setup.http.answer("1234/v1/chat/completions")
        _ = await setup.run(["serve", "studio"])
        XCTAssertEqual(setup.served().first?.startedServer, false)
        studioIsOpen(setup, loaded: #"[{"type":"llm","modelKey":"google/small","identifier":"studio","contextLength":131072,"status":"idle"}]"#,
                     server: #"{"running":true,"port":1234}"#)
        let calls = setup.calls.count
        let code = await setup.run(["stop", "studio"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.calls.dropFirst(calls).filter { !$0.hasSuffix("--json") }, ["lms unload studio"])
    }

    func testStatusShowsEachModelItsPortAndMemory() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        _ = await setup.run(["serve", "small"])
        let before = setup.out.count
        let code = await setup.run(["status"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(String(setup.out.dropFirst(before)), """
        MODEL   BACKEND         PORT   CONTEXT   MEMORY   STARTED
        small   mlx_lm.server   8080   131,072   3.0 GB   0s ago

        small: http://127.0.0.1:8080/v1, model "default_model"
        3.0 GB of the 48.0 GB the GPU can use

        """)
    }

    func testNothingRunning() async {
        let setup = makeSetup()
        var code = await setup.run(["status"])
        XCTAssertEqual(code, 0)
        XCTAssertEqual(setup.out, "No local model is running. Start one with 'shawn llm serve <alias>'.\n")
        code = await setup.run(["stop", "--all"])
        XCTAssertEqual(code, 0)
        XCTAssertTrue(setup.out.hasSuffix("· nothing to stop\n"), setup.out)
    }

    // MARK: pull

    func testPullingANewRepositoryAddsItToThisMacsFile() async {
        let setup = makeSetup(catalog: FakeCatalog(sizes: ["mlx-community/Qwen3-8B-4bit": 4 * Self.gigabyte],
                                                   shapes: ["mlx-community/Qwen3-8B-4bit": ModelShape(modelType: "qwen3")],
                                                   support: MLXSupport(types: ["qwen3"])))
        let code = await setup.run(["pull", "mlx-community/Qwen3-8B-4bit", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertTrue(setup.out.contains("== [1/1] Download qwen3-8b-4bit =="), setup.out)
        XCTAssertTrue(setup.out.contains("[dry-run] $ hf download mlx-community/Qwen3-8B-4bit"), setup.out)
        XCTAssertTrue(setup.out.contains("[dry-run] write ~/.config/shawn/llm.yaml"), setup.out)
        XCTAssertNil(setup.file(".config/shawn/llm.yaml"))
    }

    func testPullRefusesAModelMLXCannotRun() async {
        let setup = makeSetup(catalog: FakeCatalog(sizes: ["mlx-community/New-4bit": Self.gigabyte],
                                                   shapes: ["mlx-community/New-4bit": ModelShape(modelType: "qwen9")],
                                                   support: MLXSupport(types: ["qwen3"])))
        let code = await setup.run(["pull", "mlx-community/New-4bit"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm pull: mlx-lm cannot run new-4bit (its type is qwen9), so nothing was downloaded. A newer mlx-lm might: brew upgrade mlx-lm\n")
    }

    func testPullWithLMStudioUsesTheFullAddress() async {
        let setup = makeSetup()
        studioIsOpen(setup)
        let code = await setup.run(["pull", "studio", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.out, "[dry-run] would run lms get https://huggingface.co/mlx-community/Small-4bit --mlx -y\n")
    }

    // MARK: setup and doctor

    func testSetupAsksBeforeInstallingAndNeedsATerminalToAsk() async {
        let setup = makeSetup(mlx: false)
        let code = await setup.run(["setup"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertTrue(setup.err.hasSuffix("✗ shawn llm setup: not installing mlx-lm, LM Studio, OpenCode, Node.js, Pi without asking. Run it in a terminal, or add --yes\n"), setup.err)
        XCTAssertFalse(setup.calls.contains { $0.contains("brew") || $0.contains("npm") })
    }

    func testSetupInstallsPiWithItsOwnInstaller() async {
        let setup = makeSetup()
        let code = await setup.run(["setup", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        let brew = setup.harness.context.environment.brewPrefix.path
        XCTAssertTrue(setup.out.contains(#"[dry-run] $ curl -fsSL https://pi.dev/install.sh | PATH="$HOME/.local/bin:\#(brew)/bin:/usr/bin:/bin:/usr/sbin:/sbin" sh"#), setup.out)
        XCTAssertFalse(setup.out.contains("npm install"), setup.out)
        XCTAssertFalse(setup.calls.contains { $0.contains("curl") || $0.contains("npm") })
    }

    /// The AI step of the config and `shawn llm setup` run the same installer, so either one leaves the other nothing to do.
    func testSetupAndTheAIStepInstallPiTheSameWay() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let step = try String(contentsOf: repository.appendingPathComponent("config/steps/05-ai.yaml"), encoding: .utf8)
        XCTAssertTrue(step.contains("  - script: Pi\n    creates: \(LLMProgram.piLauncher)\n    run: \(LLMProgram.piInstaller)\n"), step)
    }

    func testDoctorFindsPiInTheFolderItsInstallerUses() async {
        let setup = makeSetup()
        let directory = setup.harness.sandbox.directory
        directory.write("home/.pi/agent/install/current-version", "1.4.2\n")
        directory.write("home/.pi/agent/install/releases/1.4.2/node_modules/@earendil-works/pi-coding-agent/package.json", #"{"version":"1.4.2"}"#)
        _ = await setup.run(["doctor"])
        XCTAssertTrue(setup.out.contains("  ✓ Pi            1.4.2 · coding agent\n"), setup.out)
    }

    // MARK: the registry in this repository

    /// The models tagged studio get all of their context on the Mac Studio, an M2 Ultra with 64 GB of which the GPU
    /// can use 48 GB. The sizes and shapes are what Hugging Face had on 2026-12-20.
    func testTheStudioModelsFitTheMacStudioWithAFullContext() throws {
        let repository = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let registry = ModelRegistry.parse(try String(contentsOf: repository.appendingPathComponent("config/llm/models.yaml"), encoding: .utf8))
        XCTAssertTrue(registry.issues.isEmpty, "\(registry.issues)")
        // Qwen3.5 and later keep a context in every fourth layer only.
        func qwen(_ type: String, layers: Int, heads: Int, keyValueHeads: Int) -> String {
            let kinds = (0..<layers).map { $0 % 4 == 3 ? #""full_attention""# : #""linear_attention""# }.joined(separator: ",")
            return #"{"model_type":"\#(type)","text_config":{"num_hidden_layers":\#(layers),"num_attention_heads":\#(heads),"num_key_value_heads":\#(keyValueHeads),"head_dim":256,"max_position_embeddings":262144,"layer_types":[\#(kinds)]}}"#
        }
        // Muse Glimmer keeps a full context in every fourth layer and the last 2,048 tokens in the others.
        let museKinds = (0..<52).map { $0 % 4 == 3 ? #""full_attention""# : #""sliding_attention""# }.joined(separator: ",")
        let muse = #"{"model_type":"muse_glimmer","text_config":{"num_hidden_layers":52,"num_attention_heads":32,"num_key_value_heads":2,"head_dim":128,"max_position_embeddings":1048576,"sliding_window":2048,"layer_types":[\#(museKinds)]}}"#
        let known: [String: (bytes: Int64, config: String)] = [
            "mlx-community/Qwen3.6-35B-A3B-8bit": (37_721_618_757, qwen("qwen3_5_moe", layers: 40, heads: 16, keyValueHeads: 2)),
            "mlx-community/Qwen3.8-27B-8bit": (29_501_436_760, qwen("qwen3_5", layers: 64, heads: 24, keyValueHeads: 4)),
            "mlx-community/KAT-Coder-V2.5-Dev-OptiQ-4bit": (21_930_242_138, qwen("qwen3_5_moe", layers: 40, heads: 16, keyValueHeads: 2)),
            "mlx-community/Muse-Glimmer-1.5-30B-MLX-4bit": (19_514_505_747, muse),
            "mlx-community/GLM-4.7-Flash-8bit": (31_821_178_521, #"{"model_type":"glm4_moe_lite","num_hidden_layers":47,"num_attention_heads":20,"num_key_value_heads":20,"hidden_size":2048,"max_position_embeddings":202752,"kv_lora_rank":512,"qk_rope_head_dim":64}"#),
        ]
        let studio = registry.models.filter { $0.tags.contains("studio") }
        XCTAssertEqual(Set(studio.compactMap(\.hf)), Set(known.keys))
        let gpu: Int64 = 48 << 30
        for entry in studio {
            let (bytes, config) = try XCTUnwrap(known[entry.hf ?? ""])
            let shape = try XCTUnwrap(ModelShape.parse(Data(config.utf8)))
            let choice = ContextPlanner.choose(wanted: entry.context, weights: bytes, shape: shape, gpuLimit: gpu)
            XCTAssertEqual(choice.tokens, 131_072, entry.alias)
            XCTAssertNil(choice.limit, entry.alias)
            XCTAssertEqual(MemoryEstimate(weights: bytes, shape: shape, tokens: choice.tokens).fit(limit: gpu), .fits, entry.alias)
        }
    }

    func testThunderboltSpeedComesFromTheFastestPort() {
        let json = #"{"SPThunderboltDataType":[{"receptacle_1_tag":{"current_speed_key":"Up to 40 Gb/s"}},{"receptacle_1_tag":{"current_speed_key":"Up to 120 Gb/s"}}]}"#
        XCTAssertEqual(LLMHardware.thunderboltSpeed(json), 120)
        XCTAssertNil(LLMHardware.thunderboltSpeed("{}"))
    }

    func testRecognizesRunningServers() {
        XCTAssertEqual(MLXServer.arguments(of: "/opt/homebrew/Cellar/mlx-lm/0.32.2_2/libexec/bin/python /opt/homebrew/bin/mlx_lm.server --model a/b --port 8081"),
                       ["--model", "a/b", "--port", "8081"])
        XCTAssertEqual(MLXServer.arguments(of: "python3 -m mlx_lm server --model a/b"), ["--model", "a/b"])
        XCTAssertEqual(MLXServer.arguments(of: "python3 -m mlx_lm.server --model=a/b").flatMap { MLXServer.value("--model", in: $0) }, "a/b")
        XCTAssertNil(MLXServer.arguments(of: "vim mlx_notes.txt"))
        XCTAssertEqual(SystemProcesses.parse("  123     1 /usr/bin/python3 -m mlx_lm.server\n  9 1 x\nbad line\n"),
                       [ProcessEntry(pid: 123, parent: 1, command: "/usr/bin/python3 -m mlx_lm.server"), ProcessEntry(pid: 9, parent: 1, command: "x")])
    }

    func testThePromptCacheHoldsOneLongConversationAndLeavesRoomForThreeContexts() {
        XCTAssertEqual(ServeRun.promptCacheBytes(gpuLimit: 48 * Self.gigabyte, used: 0, weights: 20 * Self.gigabyte, context: 4 * Self.gigabyte), 6_500_000_000,
                       "one and a half contexts and half a gigabyte, however much is free")
        XCTAssertEqual(ServeRun.promptCacheBytes(gpuLimit: 48 * Self.gigabyte, used: 0, weights: 32 * Self.gigabyte, context: 4 * Self.gigabyte), 3 * Self.gigabyte,
                       "less when that would not leave room for three contexts")
        XCTAssertEqual(ServeRun.promptCacheBytes(gpuLimit: 19 * Self.gigabyte, used: 9 * Self.gigabyte, weights: 3 * Self.gigabyte, context: 4 * Self.gigabyte), Self.gigabyte,
                       "never under 1 GB")
    }

    func testCompletionsOfferTheModelCommandsAndAliases() async {
        let setup = makeSetup()
        let code = await setup.harness.run(["--no-update", "completions", "zsh"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertTrue(setup.out.contains("            serve)\n              _arguments -s \\\n"), setup.out)
        XCTAssertTrue(setup.out.contains("'1:model:_shawn_models'"))
        XCTAssertTrue(setup.out.contains("'--backend[mlx or lmstudio, instead of the registry'\\''s choice]:name:(mlx lmstudio)'"), setup.out)
        XCTAssertTrue(setup.out.contains("'llm:Set up, download and serve local models, and point agents at them'"), setup.out)
        XCTAssertTrue(setup.out.contains("'--agent[The agent to set up: opencode, pi, or all (the default)]:name:(opencode pi all)'"), setup.out)
        XCTAssertTrue(setup.out.contains("shawn --no-update llm list --names"))
    }

    // MARK: tailnet

    /// This Mac, `me`, is on a tailnet with the other Mac (studio or macbook), an iPhone, a Mullvad exit node and a Mac
    /// that is offline. `handlers` is what `tailscale serve status --json` has for port 80 of this Mac.
    private func onTailnet(_ setup: Setup, me: String = "studio", handlers: String = "{}", state: String = "Running") {
        setup.harness.sandbox.shim("tailscale", "exit 0")
        let device = { (name: String, os: String, online: Bool) in
            #"{"HostName":"\#(name)","DNSName":"\#(name).tail1234.ts.net.","OS":"\#(os)","Online":\#(online)}"#
        }
        let other = me == "studio" ? "macbook" : "studio"
        let peers = [#""a":\#(device(other, "macOS", true))"#, #""b":\#(device("phone", "iOS", true))"#, #""d":\#(device("old-mac", "macOS", false))"#,
                     #""c":{"HostName":"us-lax-wg-402","DNSName":"us-lax-wg-402.mullvad.ts.net.","OS":"","Online":true}"#]
        setup.harness.launcher.respond("tailscale status --json", stdout: #"{"BackendState":"\#(state)","MagicDNSSuffix":"tail1234.ts.net","Self":\#(device(me, "macOS", true)),"Peer":{\#(peers.joined(separator: ","))}}"#)
        servesOnTailnet(setup, me: me, handlers: handlers)
    }

    private func servesOnTailnet(_ setup: Setup, me: String = "studio", handlers: String) {
        setup.harness.launcher.respond("tailscale serve status --json", stdout: #"{"Web":{"\#(me).tail1234.ts.net:80":{"Handlers":\#(handlers)}}}"#)
    }

    /// The handlers when `models` is the list of shared models, each on its port.
    private func sharing(_ models: [(alias: String, port: Int, context: Int)], also: String = "") -> String {
        let list = models.map { #"{"alias":"\#($0.alias)","api_model":"default_model","backend":"mlx","context":\#($0.context),"max_output":8192,"model":"mlx-community/\#($0.alias)"}"# }
        let text = String(decoding: try! JSONEncoder().encode("[" + list.joined(separator: ",") + "]"), as: UTF8.self)
        let proxies = models.map { #""/llm/\#($0.alias)":{"Proxy":"http://127.0.0.1:\#($0.port)"}"# }
        return "{" + ([also].filter { !$0.isEmpty } + proxies + [#""/llm/_models.json":{"Text":\#(text)}"#]).joined(separator: ",") + "}"
    }

    /// The `tailscale serve` commands that changed something.
    private func tailscaleChanges(_ setup: Setup) -> [[String]] {
        setup.harness.launcher.requests.filter { $0.displayString.hasPrefix("tailscale serve --") }.map(\.arguments)
    }

    func testServeSharesTheModelOnTheTailnetAndKeepsWhatIsThere() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        onTailnet(setup, handlers: sharing([("big", 8081, 65536)], also: #""/":{"Proxy":"http://127.0.0.1:3000"}"#))
        let code = await setup.run(["serve", "small"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(tailscaleChanges(setup), [
            ["serve", "--bg", "--yes", "--http=80", "--set-path=/llm/small", "http://127.0.0.1:8080"],
            ["serve", "--bg", "--yes", "--http=80", "--set-path=/llm/_models.json",
             #"text:[{"alias":"big","api_model":"default_model","backend":"mlx","context":65536,"max_output":8192,"model":"mlx-community/big"},"#
                + #"{"alias":"small","api_model":"default_model","backend":"mlx","context":131072,"max_output":8192,"model":"mlx-community/Small-4bit"}]"#],
        ])
        XCTAssertTrue(setup.out.hasSuffix("""
        ✓ shared on your tailnet at http://studio.tail1234.ts.net/llm/small/v1
          On another Mac on the tailnet, 'shawn llm use small' points its agents here. --local keeps it to this Mac

        """), setup.out)

        // Tailscale has it now, so serving it again changes nothing there.
        servesOnTailnet(setup, handlers: #"{"/llm/small":{"Proxy":"http://127.0.0.1:8080"},"/llm/_models.json":{"Text":"#
                        + String(decoding: try! JSONEncoder().encode(String(tailscaleChanges(setup)[1][5].dropFirst(5))), as: UTF8.self) + "}}")
        let again = await setup.fresh(["serve", "small"])
        XCTAssertEqual(again.code, 0, again.err)
        XCTAssertEqual(tailscaleChanges(setup).count, 2)
        XCTAssertTrue(again.out.hasSuffix("✓ shared on your tailnet at http://studio.tail1234.ts.net/llm/small/v1\n  On another Mac on the tailnet, 'shawn llm use small' points its agents here. --local keeps it to this Mac\n"), again.out)
    }

    func testServeLocalStopsSharingAndTheDryRunChangesNothing() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        onTailnet(setup, handlers: sharing([("small", 8080, 131072)]))
        let dry = await setup.fresh(["serve", "small", "--dry-run"])
        XCTAssertEqual(dry.code, 0, dry.err)
        // The list has the model under another name, so it would change.
        XCTAssertTrue(dry.out.contains("[dry-run] would run tailscale serve --bg --yes --http=80 --set-path=/llm/_models.json 'text:[{\"alias\":\"small\","), dry.out)
        XCTAssertFalse(dry.out.contains("--set-path=/llm/small "), "the proxy is right already")
        XCTAssertEqual(tailscaleChanges(setup), [])
        let local = await setup.fresh(["serve", "small", "--local"])
        XCTAssertEqual(local.code, 0, local.err)
        XCTAssertEqual(tailscaleChanges(setup), [
            ["serve", "--yes", "--http=80", "--set-path=/llm/_models.json", "off"],
            ["serve", "--yes", "--http=80", "--set-path=/llm/small", "off"],
        ])
        XCTAssertTrue(local.out.hasSuffix("✓ stopped sharing small on your tailnet\n"), local.out)
        XCTAssertFalse(local.out.contains("shared on"), local.out)
    }

    func testServeStillWorksWhenTheTailnetCannotHaveIt() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        onTailnet(setup, state: "Stopped")
        let stopped = await setup.fresh(["serve", "small"])
        XCTAssertEqual(stopped.code, 0, stopped.err)
        XCTAssertTrue(stopped.out.hasSuffix("· Tailscale is not connected, so only this Mac can reach small\n"), stopped.out)
        XCTAssertEqual(tailscaleChanges(setup), [])

        onTailnet(setup)
        setup.harness.launcher.respond("--set-path=/llm/small", stderr: "error: listener already exists for port 80", exit: 1)
        let failed = await setup.fresh(["serve", "small"])
        XCTAssertEqual(failed.code, 0, "the model runs either way")
        XCTAssertTrue(failed.err.contains("could not share small on your tailnet, so only this Mac can reach it: 'tailscale serve --bg --yes --http=80 --set-path=/llm/small http://127.0.0.1:8080' failed: error: listener already exists for port 80"), failed.err)
        XCTAssertEqual(tailscaleChanges(setup).count, 1, "no list names a model that cannot be reached")
    }

    func testStopStopsSharingEvenWhenTheModelIsGone() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        _ = await setup.run(["serve", "small"])
        onTailnet(setup, handlers: sharing([("small", 8080, 131072), ("big", 8081, 65536)]))
        let stop = await setup.fresh(["stop", "small"])
        XCTAssertEqual(stop.code, 0, stop.err)
        XCTAssertEqual(tailscaleChanges(setup).first, ["serve", "--bg", "--yes", "--http=80", "--set-path=/llm/_models.json",
                                                       #"text:[{"alias":"big","api_model":"default_model","backend":"mlx","context":65536,"max_output":8192,"model":"mlx-community/big"}]"#])
        XCTAssertEqual(tailscaleChanges(setup).last, ["serve", "--yes", "--http=80", "--set-path=/llm/small", "off"])
        XCTAssertTrue(stop.out.hasSuffix("✓ stopped small (mlx_lm.server), which frees 3.0 GB\n✓ stopped sharing small on your tailnet\n"), stop.out)

        // After a restart the server is gone, but Tailscale still shares it.
        let setup2 = makeSetup()
        onTailnet(setup2, handlers: sharing([("big", 8081, 65536)]))
        setup2.harness.launcher.respond("--set-path=/llm/big off", stderr: "error: failed to remove web serve: handler does not exist", exit: 1)
        let gone = await setup2.fresh(["stop", "big"])
        XCTAssertEqual(gone.code, 0, gone.err)
        XCTAssertEqual(gone.out, "· big is not running, so there is nothing to stop\n✓ stopped sharing big on your tailnet\n")
        XCTAssertEqual(tailscaleChanges(setup2), [["serve", "--yes", "--http=80", "--set-path=/llm/_models.json", "off"], ["serve", "--yes", "--http=80", "--set-path=/llm/big", "off"]])
    }

    func testUseFindsTheModelAnotherMacShares() async {
        let setup = makeSetup()
        onTailnet(setup, me: "macbook")
        let list = #"[{"alias":"small","api_model":"default_model","backend":"mlx","context":65536,"max_output":4096,"model":"mlx-community/Small-4bit"},"#
            + #"{"alias":"only-there","api_model":"default_model","backend":"mlx","context":32768,"max_output":4096,"model":"mlx-community/Other"}]"#
        setup.http.answer("studio.tail1234.ts.net/llm/_models.json", list)
        setup.http.answer("studio.tail1234.ts.net/llm/small/v1/models")
        setup.http.answer("studio.tail1234.ts.net/llm/only-there/v1/models")
        let code = await setup.run(["use", "small", "--agent", "pi"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertTrue(setup.out.hasPrefix("✓ small runs on studio, so the agents use it over Tailscale\n"), setup.out)
        XCTAssertTrue(setup.out.hasSuffix("✓ Pi now uses local/small (http://studio.tail1234.ts.net/llm/small/v1, 65,536 tokens)\n"), setup.out)
        let models = try? JSONCText(setup.file(".pi/agent/models.json") ?? "")
        XCTAssertEqual(models?.value(at: ["providers", "local", "baseUrl"]), "http://studio.tail1234.ts.net/llm/small/v1")
        XCTAssertEqual(models?.value(at: ["providers", "local", "models"]),
                       [["id": "default_model", "name": "small", "input": ["text"], "contextWindow": 65_536, "maxTokens": 4_096]])
        // Only the Mac that is online, and not the phone, the exit node or this Mac.
        XCTAssertEqual(setup.http.requests.filter { $0.contains("tail1234") || $0.contains("mullvad") },
                       ["GET studio.tail1234.ts.net/llm/_models.json", "GET studio.tail1234.ts.net/llm/small/v1/models"])

        // A model only the other Mac knows.
        let other = await setup.fresh(["use", "only-there", "--agent", "pi", "--dry-run"])
        XCTAssertEqual(other.code, 0, other.err)
        XCTAssertTrue(other.out.contains(#"+      "baseUrl": "http://studio.tail1234.ts.net/llm/only-there/v1","#), other.out)
    }

    func testUseLeavesAModelWhoseServerDoesNotAnswer() async {
        let setup = makeSetup()
        onTailnet(setup, me: "macbook")
        setup.http.answer("studio.tail1234.ts.net/llm/_models.json", #"[{"alias":"small","api_model":"default_model","backend":"mlx","context":65536,"max_output":4096,"model":"m"}]"#)
        let code = await setup.run(["use", "small", "--agent", "pi", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertTrue(setup.err.contains("studio shares small, but it does not answer. 'shawn llm serve small' on it starts it again"), setup.err)
        XCTAssertTrue(setup.out.hasPrefix("· small is not running. 'shawn llm serve small' starts it;"), setup.out)
        XCTAssertTrue(setup.out.contains(#"+      "baseUrl": "http://127.0.0.1:8080/v1","#), setup.out)
    }

    func testUseOnNamesTheMac() async {
        let setup = makeSetup()
        onTailnet(setup, me: "macbook")
        for (mac, message) in [("nope", "there is no Mac called nope on your tailnet"), ("macbook", "macbook is this Mac. Without --on, use takes the model running here"),
                               ("old-mac", "old-mac is offline"), ("Studio", "studio does not share small. 'shawn llm serve small' on it shares it")] {
            let result = await setup.fresh(["use", "small", "--on", mac, "--dry-run"])
            XCTAssertEqual(result.code, ExitCode.failure, mac)
            XCTAssertEqual(result.err, "✗ shawn llm use: \(message)\n", mac)
        }
        setup.http.answer("studio.tail1234.ts.net/llm/_models.json", #"[{"alias":"small","api_model":"default_model","backend":"mlx","context":65536,"max_output":4096,"model":"m"}]"#)
        setup.http.answer("studio.tail1234.ts.net/llm/small/v1/models")
        let found = await setup.fresh(["use", "small", "--on", "studio.tail1234.ts.net", "--agent", "pi", "--dry-run"])
        XCTAssertEqual(found.code, 0, found.err)
        XCTAssertTrue(found.out.hasPrefix("✓ small runs on studio, so the agents use it over Tailscale\n"), found.out)
    }

    func testStatusListsWhatTheTailnetShares() async {
        let setup = makeSetup()
        onTailnet(setup, handlers: sharing([("small", 8080, 131072)]))
        setup.http.answer("macbook.tail1234.ts.net/llm/_models.json", #"[{"alias":"tiny","api_model":"default_model","backend":"mlx","context":32768,"max_output":4096,"model":"m"}]"#)
        let code = await setup.run(["status"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.out, """
        No local model is running. Start one with 'shawn llm serve <alias>'.

        On your tailnet
        MODEL   MAC        CONTEXT   ADDRESS
        small   this Mac   131,072   http://studio.tail1234.ts.net/llm/small/v1
        tiny    macbook    32,768    http://macbook.tail1234.ts.net/llm/tiny/v1
        'shawn llm use <alias>' points the agents at a model on another Mac.

        """)
    }

    func testTailnetStepsAndNames() {
        let studio = Tailnet.Device(hostName: "Shawn’s Mac Studio", dnsName: "shawns-mac-studio.tail1234.ts.net", os: "macOS", online: true)
        for name in ["shawns-mac-studio", "SHAWNS-MAC-STUDIO", "shawns-mac-studio.tail1234.ts.net.", "Shawn’s Mac Studio"] { XCTAssertTrue(studio.isCalled(name), name) }
        XCTAssertFalse(studio.isCalled("shawns-mac"))
        XCTAssertEqual(studio.label, "shawns-mac-studio")
        XCTAssertNil(Tailnet.problem(nil), "without Tailscale there is nothing to say")
        XCTAssertEqual(Tailnet.problem(Tailnet.Status(state: "Running", me: Tailnet.Device(hostName: "a", dnsName: "", os: "macOS", online: true), peers: [], suffix: "")),
                       "MagicDNS is off for your tailnet, and other Macs need it to reach this one")
        XCTAssertEqual(Tailnet.unshareSteps(["small"], handlers: [:]), [], "nothing to stop sharing")
    }

    // MARK: use

    func testUseMergesIntoBothAgentsBacksUpAndThenChangesNothing() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        _ = await setup.run(["serve", "small"])
        setup.harness.sandbox.directory.write("home/.config/opencode/opencode.json", "{\n  // mine\n  \"theme\": \"dark\"\n}\n")
        let code = await setup.run(["use", "small"])
        XCTAssertEqual(code, 0, setup.err)
        let opencode = setup.file(".config/opencode/opencode.json") ?? ""
        XCTAssertTrue(opencode.hasPrefix("{\n  // mine\n  \"theme\": \"dark\",\n  \"providers\": {\n    \"local\": {\n"), opencode)
        let parsed = try? JSONCText(opencode)
        XCTAssertEqual(parsed?.value(at: ["model"]), "local/small")
        XCTAssertEqual(parsed?.value(at: ["providers", "local", "settings", "baseURL"]), "http://127.0.0.1:8080/v1")
        XCTAssertEqual(parsed?.value(at: ["providers", "local", "models", "small", "limit"]), ["context": 131_072, "input": 122_880, "output": 8_192])
        let settings = try? JSONCText(setup.file(".pi/agent/settings.json") ?? "")
        XCTAssertEqual(settings?.value, ["defaultProvider": "local", "defaultModel": "default_model"])
        XCTAssertEqual((try? JSONCText(setup.file(".pi/agent/models.json") ?? ""))?.value(at: ["providers", "local", "models"]),
                       [["id": "default_model", "name": "small", "input": ["text"], "contextWindow": 131_072, "maxTokens": 8_192]])
        let backups = setup.home.appendingPathComponent(".shawn/backups")
        let saved = FileManager.default.enumerator(atPath: backups.path)?.compactMap { $0 as? String }.filter { $0.hasSuffix("opencode.json") } ?? []
        XCTAssertEqual(saved.count, 1, "the old file is kept")
        XCTAssertTrue(setup.out.contains("✓ updated ~/.config/opencode/opencode.json (the old one is in ~/.shawn/backups/"), setup.out)
        XCTAssertTrue(setup.out.contains("✓ created ~/.pi/agent/models.json\n"), setup.out)
        XCTAssertTrue(setup.out.hasSuffix("✓ OpenCode and Pi now use local/small (http://127.0.0.1:8080/v1, 131,072 tokens)\n"), setup.out)

        let again = await setup.run(["use", "small"])
        XCTAssertEqual(again, 0, setup.err)
        XCTAssertTrue(setup.out.hasSuffix("✓ OpenCode and Pi already use local/small (http://127.0.0.1:8080/v1, 131,072 tokens). Nothing changed\n"), setup.out)
        XCTAssertEqual(setup.file(".config/opencode/opencode.json"), opencode)
    }

    func testUseDryRunPrintsTheDiffAndWritesNothing() async {
        let setup = makeSetup()
        setup.harness.sandbox.directory.write("home/.pi/agent/settings.json", "{\n  \"defaultProvider\": \"anthropic\",\n  \"defaultModel\": \"claude\"\n}\n")
        let code = await setup.run(["use", "small", "--agent", "pi", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertTrue(setup.out.hasPrefix("· small is not running. 'shawn llm serve small' starts it;"), setup.out)
        XCTAssertTrue(setup.out.contains("[dry-run] would create ~/.pi/agent/models.json\n@@ -0,0 +1,23 @@\n+{\n"), setup.out)
        XCTAssertTrue(setup.out.contains("""
        [dry-run] would change ~/.pi/agent/settings.json
        @@ -1,4 +1,4 @@
         {
        -  "defaultProvider": "anthropic",
        -  "defaultModel": "claude"
        +  "defaultProvider": "local",
        +  "defaultModel": "default_model"
         }

        """), setup.out)
        XCTAssertTrue(setup.out.hasSuffix("· Pi's default model was anthropic/claude\n[dry-run] nothing was written\n"), setup.out)
        XCTAssertFalse(setup.out.contains("opencode"))
        XCTAssertNil(setup.file(".pi/agent/models.json"))
        XCTAssertEqual(setup.file(".pi/agent/settings.json"), "{\n  \"defaultProvider\": \"anthropic\",\n  \"defaultModel\": \"claude\"\n}\n")
    }

    func testAFileUseCannotReadLeavesEveryFileAlone() async {
        let setup = makeSetup()
        setup.harness.sandbox.directory.write("home/.config/opencode/opencode.json", "{\n  \"a\": 1\n  \"b\": 2\n}\n")
        let code = await setup.run(["use", "small"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm use: ~/.config/opencode/opencode.json, line 3: expected a comma or a closing brace. Fix it, then run this again; nothing was changed\n")
        XCTAssertNil(setup.file(".pi/agent/models.json"))
        XCTAssertNil(setup.file(".pi/agent/settings.json"))
    }

    func testUseDoesNotWriteThroughALink() async {
        let setup = makeSetup()
        let target = setup.harness.sandbox.directory.write("home/dotfiles/opencode.json", "{}\n")
        let link = setup.home.appendingPathComponent(".config/opencode/opencode.json")
        try? FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let code = await setup.run(["use", "small", "--agent", "opencode"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertTrue(setup.err.hasPrefix("✗ shawn llm use: ~/.config/opencode/opencode.json is a link to ~/dotfiles/opencode.json, and 'shawn llm use' does not write through links."), setup.err)
        XCTAssertEqual(try? FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertEqual(setup.file("dotfiles/opencode.json"), "{}\n")
    }

    func testUsePointsAtExoForAModelExoHasNotLoaded() async {
        let setup = makeSetup()
        let code = await setup.run(["use", "cluster", "--agent", "pi", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertTrue(setup.out.hasPrefix("· cluster is not running. 'shawn llm cluster serve cluster' loads it on exo\n"), setup.out)
        XCTAssertTrue(setup.out.contains(#"+      "baseUrl": "http://127.0.0.1:52415/v1","#), setup.out)
        XCTAssertTrue(setup.out.contains(#"+          "id": "mlx-community/Huge","#), setup.out)
    }

    func testASmallContextLowersOpenCodesKeepUntilALargerOneIsInUse() async {
        let setup = makeSetup(local: "models:\n  tiny:\n    hf: mlx-community/Tiny-4bit\n    context: 32768\n")
        setup.harness.sandbox.directory.write("home/.config/opencode/opencode.json", "{\n  \"theme\": \"dark\"\n}\n")
        _ = await setup.run(["use", "tiny", "--agent", "opencode"])
        XCTAssertEqual((try? JSONCText(setup.file(".config/opencode/opencode.json") ?? ""))?.value(at: ["compaction"]), ["keep": ["tokens": 5_000]])
        XCTAssertTrue(setup.out.contains("· OpenCode keeps 5,000 tokens when it compacts, for every model, until a model with a larger context is in use\n"), setup.out)
        XCTAssertEqual(setup.file(".shawn/llm/agents.json"), "{\n  \"opencodeKeep\" : {\n    \"wrote\" : 5000\n  }\n}")
        _ = await setup.run(["use", "small", "--agent", "opencode"])
        XCTAssertNil((try? JSONCText(setup.file(".config/opencode/opencode.json") ?? ""))?.value(at: ["compaction"]), setup.file(".config/opencode/opencode.json") ?? "")
        XCTAssertNil(setup.file(".shawn/llm/agents.json"), "nothing left to put back")
    }

    func testAgentFilesFollowTheirEnvironmentVariables() {
        let directory = TempDirectory()
        let plain = AgentFiles(environment: .sandbox(root: directory.url, baseEnvironment: [:]))
        XCTAssertEqual(plain.opencode.path, directory.url.path + "/home/.config/opencode/opencode.jsonc")
        XCTAssertEqual(plain.piModels.path, directory.url.path + "/home/.pi/agent/models.json")
        let moved = AgentFiles(environment: .sandbox(root: directory.url, baseEnvironment: ["XDG_CONFIG_HOME": "/elsewhere/config", "PI_CODING_AGENT_DIR": "/elsewhere/pi"]))
        XCTAssertEqual(moved.opencode.path, "/elsewhere/config/opencode/opencode.jsonc")
        XCTAssertEqual(moved.piSettings.path, "/elsewhere/pi/settings.json")
        let relative = AgentFiles(environment: .sandbox(root: directory.url, baseEnvironment: ["XDG_CONFIG_HOME": "config"]))
        XCTAssertEqual(relative.opencode, plain.opencode, "a relative path is ignored, as the XDG spec says")
    }

    // MARK: bench

    private func reply(prompt: Int, output: Int, first: Double, last: Double) -> [StreamedLine] {
        [
            StreamedLine(text: #"data: {"choices":[{"delta":{"role":"assistant"}}]}"#, elapsed: 0.01),
            StreamedLine(text: #"data: {"choices":[{"delta":{"content":"1"}}]}"#, elapsed: first),
            StreamedLine(text: "", elapsed: first),
            StreamedLine(text: #"data: {"choices":[{"delta":{"content":"2"}}]}"#, elapsed: last),
            StreamedLine(text: #"data: {"choices":[],"usage":{"prompt_tokens":\#(prompt),"completion_tokens":\#(output)}}"#, elapsed: last),
            StreamedLine(text: "data: [DONE]", elapsed: last),
        ]
    }

    func testBenchMeasuresEachRunAndKeepsTheRecords() async {
        let setup = makeSetup()
        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        _ = await setup.run(["serve", "small"])
        setup.http.stream("8080/v1/chat/completions", [
            reply(prompt: 70, output: 8, first: 0.2, last: 0.3),
            reply(prompt: 1000, output: 100, first: 0.5, last: 2.5),
            reply(prompt: 1000, output: 100, first: 1.0, last: 3.0),
        ])
        let csv = setup.home.appendingPathComponent("bench.csv")
        let code = await setup.run(["bench", "--prompt", "1000", "--output", "100", "--runs", "2", "--csv", csv.path])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertTrue(setup.out.hasSuffix("""
        measuring small on mlx_lm.server (http://127.0.0.1:8080/v1): 2 runs of 1,000 prompt tokens, 100 output tokens each, after one warm-up request

        PROMPT   CACHED   TTFT     PREFILL       OUTPUT   DECODE
        1,000    0        0.50 s   2,000 tok/s   100      50.0 tok/s
        1,000    0        1.00 s   1,000 tok/s   100      50.0 tok/s
        median            0.75 s   1,500 tok/s            50.0 tok/s
        · added 2 runs to ~/.shawn/llm/bench.jsonl
        · wrote ~/bench.csv

        """), setup.out)
        let requests = setup.http.requests.filter { $0.hasPrefix("STREAM 8080/v1/chat/completions") }
        XCTAssertEqual(requests.count, 3)
        XCTAssertTrue(requests[1].contains(#""max_tokens":100"#) && requests[1].contains(#""model":"default_model""#) && requests[1].contains(#""include_usage":true"#), requests[1])
        XCTAssertNotEqual(requests[1].prefix(120), requests[2].prefix(120), "each prompt starts differently")
        let history = setup.file(".shawn/llm/bench.jsonl")?.split(separator: "\n") ?? []
        XCTAssertEqual(history.count, 2)
        XCTAssertTrue(history[0].contains(#""decode_tps":50"#) && history[0].contains(#""model":"small""#) && history[0].contains(#""chip":"Apple M3 Ultra""#), String(history[0]))
        let rows = (try? String(contentsOf: csv, encoding: .utf8))?.split(separator: "\n") ?? []
        XCTAssertEqual(rows.first.map(String.init), BenchRecord.csvHeader)
        XCTAssertEqual(rows.count, 3)
        XCTAssertTrue(rows[1].hasSuffix(",small,mlx,mlx-community/Small-4bit,131072,1000,0,100,0.500,2000.000,50.000"), String(rows[1]))
    }

    func testBenchNeedsARunningModelThatHasRoom() async {
        let setup = makeSetup()
        let none = await setup.run(["bench"])
        XCTAssertEqual(none, ExitCode.usage)
        XCTAssertEqual(setup.err, "✗ shawn llm bench: no model is running where it can be reached. Start one with: shawn llm serve <alias>\n")

        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        _ = await setup.run(["serve", "small"])
        let big = await setup.run(["bench", "small", "--prompt", "200000"])
        XCTAssertEqual(big, ExitCode.usage)
        XCTAssertTrue(setup.err.hasSuffix("✗ shawn llm bench: a 200,000-token prompt and 256 output tokens do not fit in the 131,072-token context small was served with\n"), setup.err)

        let dry = await setup.run(["bench", "--dry-run"])
        XCTAssertEqual(dry, 0, setup.err)
        XCTAssertTrue(setup.out.hasSuffix("[dry-run] would measure small on mlx_lm.server (http://127.0.0.1:8080/v1): one warm-up request, then 3 runs of 512 and 4,096 prompt tokens, 256 output tokens each\n[dry-run] would add the runs to ~/.shawn/llm/bench.jsonl\n"), setup.out)
        XCTAssertFalse(setup.http.requests.contains { $0.hasPrefix("STREAM") })
    }

    // MARK: chat

    func testChatOpensExosDashboardWhenExoRuns() async {
        let setup = makeSetup()
        setup.http.answer("52415/node_id", #""abc""#)
        let code = await setup.run(["chat", "--dry-run"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.out, "[dry-run] would open exo's dashboard, http://localhost:52415/\n")
    }

    func testChatNeedsAReachableModel() async {
        let setup = makeSetup()
        let code = await setup.run(["chat", "small"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm chat: small is not running. Start it with: shawn llm serve small\n")

        download("mlx-community/Small-4bit", weights: 3000, in: setup)
        serverComesUp(setup)
        _ = await setup.run(["serve", "small"])
        setup.harness.sandbox.directory.write("config/llm/chat.html", "<p>chat</p>")
        let dry = await setup.run(["chat", "--dry-run", "--no-open"])
        XCTAssertEqual(dry, 0, setup.err)
        XCTAssertTrue(setup.out.hasSuffix("[dry-run] would serve a chat page for small on 127.0.0.1, a free port, and print it\n"), setup.out)
    }

    // MARK: cluster

    private func exoInstalled(_ setup: Setup, version: String = "1.0.71") {
        setup.harness.sandbox.directory.write("Applications/EXO.app/Contents/Info.plist", """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict><key>CFBundleShortVersionString</key><string>\(version)</string></dict></plist>
        """)
    }

    private func thunderbolt(_ setup: Setup, speed: Int, rdma: String) {
        setup.harness.launcher.respond("SPThunderboltDataType", stdout: #"{"SPThunderboltDataType":[{"receptacle_1_tag":{"current_speed_key":"Up to \#(speed) Gb/s"}}]}"#)
        setup.harness.launcher.respond("rdma_ctl", stdout: rdma + "\n")
    }

    private func exoRuns(_ setup: Setup, _ state: Data, node: String = "n1") {
        setup.http.answer("52415/node_id", "\"\(node)\"")
        setup.http.answer("52415/state", String(decoding: state, as: UTF8.self))
        setup.processes.listening.insert(52415)
    }

    func testClusterInitWithoutExoExplainsWhatOneMacNeeds() async {
        let setup = makeSetup(gpuLimit: 19 * Self.gigabyte)
        thunderbolt(setup, speed: 40, rdma: "disabled")
        let code = await setup.run(["cluster", "init", "--dry-run"])
        XCTAssertEqual(code, ExitCode.failure)
        XCTAssertEqual(setup.out, """
        This Mac
          ✓ chip          Apple M3 Ultra (Mac15,14)
          ✓ memory        64 GB, of which the GPU can use 19.0 GB
          · Thunderbolt   40 Gb/s, not Thunderbolt 5, so no RDMA
          · RDMA          disabled
          ✗ exo           not installed. 'shawn llm setup --exo' installs it

        With one Mac, a cluster helps only with a model too large for it. This Mac's GPU can use 19.0 GB.
        A model that fits runs faster here alone, with 'shawn llm serve', because exo passes data between the Macs for every token.
        Too large for this Mac in the registry: cluster.

        RDMA
          This Mac's Thunderbolt runs at 40 Gb/s. RDMA needs Thunderbolt 5 on every Mac, so this one clusters over TCP:
          it works, with more delay between the Macs.

        """)
        XCTAssertFalse(setup.calls.contains { $0.contains("open") }, "\(setup.calls)")
    }

    func testClusterInitOpensExoAndPrintsTheRDMASteps() async {
        final class Desktop: DesktopActions, @unchecked Sendable {
            let http: FakeLocalHTTP
            var opened: [URL] = []
            init(http: FakeLocalHTTP) { self.http = http }
            func open(_ url: URL) {
                opened.append(url)
                http.answer("52415/node_id", "\"n1\"")
                http.answer("52415/state", String(decoding: ExoFixture.state(nodes: ["n1": ExoFixture.node("studio", chip: "Apple M3 Ultra", memoryGB: 512, rdma: false)]), as: UTF8.self))
            }
            func copy(_ text: String) {}
        }
        let setup = makeSetup()
        let desktop = Desktop(http: setup.http)
        setup.harness.context.services.desktop = desktop
        exoInstalled(setup)
        thunderbolt(setup, speed: 120, rdma: "disabled")

        let dry = await setup.fresh(["cluster", "init", "--dry-run"])
        XCTAssertEqual(dry.code, 0, dry.err)
        XCTAssertTrue(dry.out.contains("[dry-run] would open EXO and wait for it to answer on port 52415\n"), dry.out)
        XCTAssertEqual(desktop.opened, [])

        let (code, out, err) = await setup.fresh(["cluster", "init"])
        XCTAssertEqual(code, 0, err)
        XCTAssertEqual(desktop.opened.map(\.lastPathComponent), ["EXO.app"])
        for line in [
            "  ✓ Thunderbolt   120 Gb/s, Thunderbolt 5\n",
            "  ✓ exo           version 1.0.71\n",
            "  ✓ exo           running, dashboard at http://localhost:52415/\n",
            "With one Mac, a cluster helps only with a model too large for it.",
            "  2. Use the same exo on every Mac: this one runs 1.0.71. A Mac on another version does not join.\n",
            "    5. Type rdma_ctl enable and press Return.\n",
            "  · on a Mac Studio, leave the Thunderbolt 5 port next to the Ethernet port free: RDMA does not work on it\n",
        ] {
            XCTAssertTrue(out.contains(line), "missing \(line) in\n\(out)")
        }
    }

    func testClusterStatusListsTheMacsAndWhatEachLacks() async {
        let setup = makeSetup()
        exoInstalled(setup)
        exoRuns(setup, ExoFixture.state(
            nodes: ["n1": ExoFixture.node("studio", chip: "Apple M3 Ultra", memoryGB: 512),
                    "n2": ExoFixture.node("mini", chip: "Apple M4 Pro", memoryGB: 64, os: "26.3", build: "25D10", speed: "Up to 80 Gb/s", rdma: false)],
            links: [["n1", "n2", "tcp"]],
            instances: [("i1", "mlx-community/Huge", "MlxRingInstance", ["n1": "Ready", "n2": "Loading"])]))
        let code = await setup.run(["cluster", "status"])
        XCTAssertEqual(code, 0, setup.err)
        XCTAssertEqual(setup.out, """
        MAC                 CHIP                         MEMORY   MACOS          THUNDERBOLT   RDMA
        studio (this Mac)   Mac Studio, Apple M3 Ultra   512 GB   26.2 (25C56)   120 Gb/s      on
        mini                Mac Studio, Apple M4 Pro     64 GB    26.3 (25D10)   80 Gb/s       off
        exo 1.0.71 on this Mac · 1 link between the Macs, 0 over RDMA

          · version       This exo does not list Macs on other versions. Every Mac needs exo 1.0.71; one on another version stays out of this table
          ! macOS         The Macs run different builds (26.2 25C56 on studio; 26.3 25D10 on mini). RDMA needs the same build on all of them, betas included
          · RDMA          mini has Thunderbolt 5 with RDMA off. 'shawn llm cluster init' on it says how to turn it on

          · cluster       loading on 2 Macs: studio ready, mini loading

        """)
    }

    func testClusterServeRefusesASecondCopyThenPlacesTheModel() async {
        let setup = makeSetup()
        let state = ExoFixture.state(nodes: ["n1": ExoFixture.node("studio", chip: "Apple M3 Ultra", memoryGB: 512),
                                             "n2": ExoFixture.node("studio2", chip: "Apple M3 Ultra", memoryGB: 512)],
                                     links: [["n1", "n2", "rdma"]])
        exoRuns(setup, state)
        setup.processes.add(77, "/opt/homebrew/bin/python3 /opt/homebrew/bin/mlx_lm.server --model mlx-community/Huge --port 8080", memory: 20 * Self.gigabyte)
        let twice = await setup.run(["cluster", "serve", "cluster"])
        XCTAssertEqual(twice, ExitCode.failure)
        XCTAssertEqual(setup.err, "✗ shawn llm cluster serve: mlx_lm.server already has cluster loaded and holds 20.0 GB. A second copy on exo would take as much memory again. Stop the first one: shawn llm stop cluster\n")

        _ = setup.processes.signal(77, SIGTERM)
        // Tensor first, over RDMA, then layers; exo turns both down here.
        setup.http.answer("52415/instance/placement", status: 400, #"{"detail":"Insufficient memory"}"#)
        let refused = await setup.fresh(["cluster", "serve", "cluster", "--nodes", "2", "--dry-run"])
        XCTAssertEqual(refused.code, ExitCode.failure)
        XCTAssertEqual(refused.err, "✗ shawn llm cluster serve: exo cannot place cluster: Insufficient memory\n")
        XCTAssertEqual(setup.http.requests.filter { $0.hasPrefix("GET 52415/instance") }, [
            "GET 52415/instance/placement?model_id=mlx-community/Huge&sharding=Tensor&instance_meta=MlxJaccl&min_nodes=2",
            "GET 52415/instance/placement?model_id=mlx-community/Huge&sharding=Pipeline&instance_meta=MlxJaccl&min_nodes=2",
        ])

        setup.http.answer("52415/instance/placement", "{}")
        setup.http.answer("52415/place_instance", #"{"message":"Command received."}"#)
        let tooMany = await setup.fresh(["cluster", "serve", "cluster", "--nodes", "3", "--dry-run"])
        XCTAssertEqual(tooMany.code, ExitCode.failure)
        XCTAssertEqual(tooMany.err, "✗ shawn llm cluster serve: --nodes 3, but the cluster has 2 Macs. 'shawn llm cluster status' lists them\n")

        let dry = await setup.fresh(["cluster", "serve", "cluster", "--nodes", "2", "--dry-run"])
        XCTAssertEqual(dry.code, 0, dry.err)
        XCTAssertEqual(dry.out, """
        [dry-run] would ask exo to load cluster, mlx-community/Huge, on at least 2 Macs, split by tensor, over RDMA
          exo would download to each Mac that does not have it

        """)
        XCTAssertFalse(setup.http.requests.contains { $0.hasPrefix("POST") })

        let (code, out, err) = await setup.fresh(["cluster", "serve", "cluster", "--nodes", "2"])
        XCTAssertEqual(code, 0, err)
        XCTAssertEqual(setup.http.requests.last, #"POST 52415/place_instance {"instance_meta":"MlxJaccl","min_nodes":2,"model_id":"mlx-community\/Huge","sharding":"Tensor"}"#)
        XCTAssertEqual(out, """
        ✓ exo is loading cluster, split by tensor, over RDMA
          It first downloads to each Mac that does not have it. 'shawn llm cluster status' and http://localhost:52415/ show how far it is.
          Once it is ready: shawn llm use cluster

        """)
        XCTAssertEqual(setup.served().map { "\($0.alias) \($0.backend) \($0.apiModel) \($0.port)" }, ["cluster exo mlx-community/Huge 52415"])
    }

    func testAModelOnExoShowsUpEverywhereAndStops() async {
        let setup = makeSetup()
        let state = ExoFixture.state(nodes: ["n1": ExoFixture.node("studio", chip: "Apple M3 Ultra", memoryGB: 512)],
                                     instances: [("i1", "mlx-community/Huge", "MlxRingInstance", ["n1": "Ready"])])
        exoRuns(setup, state)

        let status = await setup.fresh(["status"])
        XCTAssertTrue(status.out.hasPrefix("""
        MODEL     BACKEND   PORT    CONTEXT   MEMORY   STARTED
        cluster   exo       52415   262,144   ?        not by shawn
        """), status.out)
        XCTAssertTrue(status.out.contains("cluster: http://127.0.0.1:52415/v1, model \"mlx-community/Huge\"\n"), status.out)
        XCTAssertTrue(status.out.hasSuffix("exo spreads its models over the Macs in the cluster. 'shawn llm cluster status' shows them.\n"), status.out)

        let use = await setup.fresh(["use", "cluster", "--agent", "opencode", "--dry-run"])
        XCTAssertEqual(use.code, 0, use.err)
        XCTAssertTrue(use.out.contains(#""baseURL": "http://127.0.0.1:52415/v1""#), use.out)
        XCTAssertTrue(use.out.contains(#""modelID": "mlx-community/Huge""#), use.out)

        let dry = await setup.fresh(["stop", "cluster", "--dry-run"])
        XCTAssertEqual(dry.code, 0, dry.err)
        XCTAssertEqual(dry.out, "[dry-run] would ask exo to unload cluster (instance i1)\n")
        setup.http.answer("52415/instance/i1", #"{"message":"Command received."}"#)
        let stop = await setup.fresh(["stop", "cluster"])
        XCTAssertEqual(stop.code, 0, stop.err)
        XCTAssertEqual(setup.http.requests.last, "DELETE 52415/instance/i1")

        let serve = await setup.fresh(["serve", "cluster"])
        XCTAssertEqual(serve.code, ExitCode.failure)
        XCTAssertEqual(serve.err, "✗ shawn llm serve: cluster runs on exo. 'shawn llm cluster serve cluster' loads it\n")
    }
}
