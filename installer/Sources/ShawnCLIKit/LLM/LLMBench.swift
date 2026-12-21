import Foundation
import ShawnCore
import ShawnLLM

struct LLMBenchCommand: BuiltinCommand {
    let name = "llm bench"
    let section = BuiltinSection.models
    let summary = "Measure how fast a running model reads and writes"
    let usage = "[alias] [--prompt N[,N...]] [--output N] [--runs N] [--csv FILE] [--dry-run]"
    let details: String? = """
    Sends one short request to warm the model up, then each prompt size --runs times. Every prompt starts with a line \
    no earlier one had, so no prompt cache can answer for the model. TTFT is the time to the first token. Prefill is \
    the prompt tokens the server did not have cached, divided by TTFT. Decode is the output tokens divided by the time \
    from the first token to the last. Each run is added to ~/.shawn/llm/bench.jsonl, and --csv writes this bench's \
    runs to a file too.
    """
    let options = [
        OptionSpec("prompt", value: "N[,N...]", "Prompt sizes in tokens (default 512,4096)"),
        OptionSpec("output", value: "N", "Output tokens to ask for (default 256)"),
        OptionSpec("runs", value: "N", "Runs per prompt size (default 3)"),
        OptionSpec("csv", value: "FILE", "Also write the runs to this CSV file"),
        OptionSpec("dry-run", short: "n", "Show what would be sent; send nothing"),
    ]

    func run(_ arguments: [String], context: CLIContext) async -> Int32 {
        let (parsed, code) = parse(arguments, context: context)
        guard let parsed else { return code }
        guard parsed.positionals.count <= 1 else {
            context.fail("shawn \(name): takes at most one model")
            return ExitCode.usage
        }
        func number(_ option: String, _ fallback: Int, range: ClosedRange<Int>) -> Int? {
            guard let text = parsed.value(option) else { return fallback }
            guard let value = Int(text.replacingOccurrences(of: ",", with: "")), range.contains(value) else {
                context.fail("shawn \(name): --\(option) takes a number from \(range.lowerBound) to \(LLMText.tokens(range.upperBound)), not '\(text)'")
                return nil
            }
            return value
        }
        var sizes = [512, 4096]
        if let text = parsed.value("prompt") {
            let values = text.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
            guard !values.isEmpty, values.allSatisfy({ $0 != nil && (64...1_000_000).contains($0!) }) else {
                context.fail("shawn \(name): --prompt takes token counts from 64 up, separated by commas, such as 512,4096")
                return ExitCode.usage
            }
            sizes = values.compactMap { $0 }
        }
        guard let output = number("output", 256, range: 8...100_000), let runs = number("runs", 3, range: 1...100) else { return ExitCode.usage }

        let runtime = LLMRuntime(context: context)
        guard let target = await runtime.reachableModel(parsed.positionals.first, command: "bench") else {
            return parsed.positionals.isEmpty ? ExitCode.usage : ExitCode.failure
        }
        if let context = target.served?.context ?? target.context, let largest = sizes.max(), largest + output > context {
            runtime.context.fail("shawn \(name): a \(LLMText.tokens(largest))-token prompt and \(LLMText.tokens(output)) output tokens do not fit in the \(LLMText.tokens(context))-token context \(target.name) was served with")
            return ExitCode.usage
        }
        return await BenchRunner(runtime: runtime, target: target, sizes: sizes, output: output, runs: runs,
                                 csv: parsed.value("csv").map { path in
                                     let expanded = PathExpansion.expandTilde(path, home: context.environment.home)
                                     return expanded.hasPrefix("/") ? URL(fileURLWithPath: expanded) : context.currentDirectory.appendingPathComponent(expanded)
                                 },
                                 dryRun: parsed.has("dry-run")).start()
    }
}

/// A measured run as `bench.jsonl` and the CSV file record it.
struct BenchRecord: Codable, Equatable {
    var date: String
    var mac: String
    var chip: String
    var memoryGB: Int
    var model: String
    var backend: String
    var repository: String
    var context: Int?
    var promptTokens: Int
    var cachedTokens: Int
    var outputTokens: Int
    var ttftSeconds: Double
    var prefillTokensPerSecond: Double?
    var decodeTokensPerSecond: Double?

    enum CodingKeys: String, CodingKey {
        case date, mac, chip, model, backend, repository, context
        case memoryGB = "memory_gb"
        case promptTokens = "prompt_tokens"
        case cachedTokens = "cached_tokens"
        case outputTokens = "output_tokens"
        case ttftSeconds = "ttft_s"
        case prefillTokensPerSecond = "prefill_tps"
        case decodeTokensPerSecond = "decode_tps"
    }

    static let csvHeader = "date,mac,chip,memory_gb,model,backend,repository,context,prompt_tokens,cached_tokens,output_tokens,ttft_s,prefill_tps,decode_tps"

    var csvLine: String {
        func field(_ text: String) -> String { text.contains(",") || text.contains("\"") ? "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : text }
        func decimal(_ value: Double?) -> String { value.map { String(format: "%.3f", $0) } ?? "" }
        return [field(date), field(mac), field(chip), String(memoryGB), field(model), field(backend), field(repository), context.map(String.init) ?? "",
                String(promptTokens), String(cachedTokens), String(outputTokens), decimal(ttftSeconds), decimal(prefillTokensPerSecond),
                decimal(decodeTokensPerSecond)].joined(separator: ",")
    }
}

struct BenchRunner {
    let runtime: LLMRuntime
    let target: RunningModel
    let sizes: [Int]
    let output: Int
    let runs: Int
    let csv: URL?
    let dryRun: Bool

    private var context: CLIContext { runtime.context }
    private var url: URL { URL(string: target.baseURL + "/chat/completions")! }
    /// A slow first token on a large model is normal; a reply that stalls this long is not.
    static let timeout: TimeInterval = 600

    func start() async -> Int32 {
        let style = context.style
        let backend = target.backend.displayName
        let plan = "\(runs) run\(runs == 1 ? "" : "s") of \(sizes.map(LLMText.tokens).joined(separator: " and ")) prompt tokens, \(LLMText.tokens(output)) output tokens each"
        if dryRun {
            context.out.line("\(LLMText.dryRun) would measure \(style.accent(target.name)) on \(backend) (\(target.baseURL)): one warm-up request, then \(plan)")
            context.out.line(style.muted("\(LLMText.dryRun) would add the runs to \(display(runtime.files.bench))" + (csv.map { " and write \(display($0))" } ?? "")))
            return ExitCode.ok
        }
        context.out.line("measuring \(style.accent(target.name)) on \(backend) (\(target.baseURL)): \(plan), after one warm-up request")
        switch await send(tokens: 64, output: 8) {
        case .failure(let failure):
            context.fail("shawn llm bench: the warm-up request failed: \(failure)")
            return ExitCode.failure
        case .success: break
        }

        var table = TextTable(header: ["PROMPT", "CACHED", "TTFT", "PREFILL", "OUTPUT", "DECODE"])
        var records: [BenchRecord] = []
        var medianRows: Set<Int> = []
        var failed = false
        for size in sizes {
            var measured: [BenchRun] = []
            for _ in 0..<runs {
                switch await send(tokens: size, output: output) {
                case .failure(let failure):
                    context.fail("shawn llm bench: a \(LLMText.tokens(size))-token run failed: \(failure)")
                    failed = true
                case .success(let run):
                    measured.append(run)
                    table.rows.append(row(run))
                    records.append(record(run))
                }
            }
            if measured.count > 1 {
                medianRows.insert(table.rows.count)
                table.rows.append(["median", "", seconds(Benchmark.median(measured.map(\.firstToken))),
                                   rate(Benchmark.median(measured.compactMap(\.prefillRate))), "",
                                   rate(Benchmark.median(measured.compactMap(\.decodeRate)))])
            }
            if measured.contains(where: { $0.outputTokens < 32 }) {
                context.warn("the model stopped after fewer than 32 tokens in some runs, so their decode speed is rough")
            }
            if measured.contains(where: { !$0.countsFromServer }) {
                context.warn("the server sent no token counts, so the output was counted in chunks and the prefill speed is unknown")
            }
        }
        if !table.rows.isEmpty {
            context.out.line()
            for line in table.lines(paint: { row, _, text in
                guard let row else { return style.muted(text) }
                return medianRows.contains(row) ? style.bold(text) : text
            }) { context.out.line(line) }
        }
        if !records.isEmpty { save(records) }
        return failed ? ExitCode.failure : ExitCode.ok
    }

    private func send(tokens: Int, output: Int) async -> Result<BenchRun, Benchmark.Failure> {
        let nonce = UUID().uuidString.prefix(8)
        let body = Benchmark.request(model: target.apiModel, prompt: Benchmark.prompt(tokens: tokens, nonce: String(nonce)), output: output)
        guard let data = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]) else { return .failure(Benchmark.Failure("could not write the request")) }
        guard let answer = await context.services.localHTTP.stream(url, body: data, timeout: Self.timeout) else {
            return .failure(Benchmark.Failure("\(target.baseURL) did not answer"))
        }
        guard answer.status == 200 else {
            let text = answer.lines.map(\.text).joined(separator: " ").prefix(300)
            return .failure(Benchmark.Failure("the server answered \(answer.status)" + (text.isEmpty ? "" : ": \(text)")))
        }
        return Benchmark.measure(answer.lines.map { ($0.text, $0.elapsed) })
    }

    private func row(_ run: BenchRun) -> [String] {
        [run.countsFromServer ? LLMText.tokens(run.promptTokens) : "?", run.cachedTokens > 0 ? LLMText.tokens(run.cachedTokens) : "0",
         seconds(run.firstToken), rate(run.prefillRate), LLMText.tokens(run.outputTokens), rate(run.decodeRate)]
    }

    private func seconds(_ value: Double?) -> String { value.map { String(format: "%.2f s", $0) } ?? "?" }

    private func rate(_ value: Double?) -> String {
        guard let value else { return "?" }
        return (value >= 100 ? LLMText.tokens(Int(value.rounded())) : String(format: "%.1f", value)) + " tok/s"
    }

    private func record(_ run: BenchRun) -> BenchRecord {
        let machine = runtime.machine
        let formatter = ISO8601DateFormatter()
        return BenchRecord(date: formatter.string(from: context.services.clock.now()), mac: machine.model, chip: machine.chip,
                           memoryGB: Int((Double(machine.memoryBytes) / Double(1 << 30)).rounded()), model: target.name, backend: target.backend.rawValue,
                           repository: target.model, context: target.served?.context ?? target.context, promptTokens: run.promptTokens,
                           cachedTokens: run.cachedTokens, outputTokens: run.outputTokens, ttftSeconds: run.firstToken,
                           prefillTokensPerSecond: run.prefillRate, decodeTokensPerSecond: run.decodeRate)
    }

    private func save(_ records: [BenchRecord]) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let lines = records.compactMap { try? encoder.encode($0) }.map { String(decoding: $0, as: UTF8.self) + "\n" }.joined()
        do {
            try append(lines, to: runtime.files.bench)
            context.out.line(context.style.muted("· added \(records.count) run\(records.count == 1 ? "" : "s") to \(display(runtime.files.bench))"))
        } catch {
            context.warn("could not add the runs to \(display(runtime.files.bench)): \(error)")
        }
        guard let csv else { return }
        do {
            let exists = FileManager.default.fileExists(atPath: csv.path)
            try append((exists ? "" : BenchRecord.csvHeader + "\n") + records.map { $0.csvLine + "\n" }.joined(), to: csv)
            context.out.line(context.style.muted("· \(exists ? "added the runs to" : "wrote") \(display(csv))"))
        } catch {
            context.fail("shawn llm bench: could not write \(display(csv)): \(error)")
        }
    }

    private func append(_ text: String, to file: URL) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !FileManager.default.fileExists(atPath: file.path) { FileManager.default.createFile(atPath: file.path, contents: nil) }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
    }

    private func display(_ url: URL) -> String { PathExpansion.abbreviate(url.path, home: context.environment.home) }
}
