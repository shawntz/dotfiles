import Foundation
import ShawnCore

/// Downloads one model from Hugging Face with the `hf` tool that comes with mlx-lm, and lists it in this Mac's
/// `llm.yaml` unless the config already does. No step file can name this: the app's picker and `shawn llm pull` make it.
public struct ModelDownloadAction: Action {
    public let repository: String
    /// What `shawn llm` will call it.
    public let alias: String
    /// Whether to write the alias to `llm.yaml`. False for a model the registry already has.
    public let addsToLocalFile: Bool
    public let sizeBytes: Int64?

    public static let kind = "model"
    /// Left free on the disk after a download.
    static let reserve: Int64 = 5_000_000_000

    public init(repository: String, alias: String, addsToLocalFile: Bool, sizeBytes: Int64? = nil) {
        self.repository = repository
        self.alias = alias
        self.addsToLocalFile = addsToLocalFile
        self.sizeBytes = sizeBytes
    }

    public var title: String { repository.split(separator: "/").last.map(String.init) ?? repository }
    public var subtitle: String? { "hf download \(repository)" }

    /// `hf` comes with Homebrew's mlx-lm, which does not put it on the PATH. Any other one will do as well.
    public static func downloader(environment: SystemEnvironment) -> String? {
        let bundled = environment.brewPrefix.appendingPathComponent("opt/mlx-lm/libexec/bin/hf").path
        return FileManager.default.isExecutableFile(atPath: bundled) ? bundled : environment.resolveExecutable("hf")
    }

    /// A step with one item per download, for the engine to run.
    public static func step(id: String, title: String, subtitle: String? = nil, downloads: [ModelDownloadAction]) -> PlannedStep {
        let source = SourceRef(file: ModelRegistry.fileName)
        let items = downloads.enumerated().map { index, action in
            PlannedItem(config: ItemConfig(stepID: id, index: index, kind: kind, value: .string(action.repository), options: YAMLMap(),
                                           note: action.sizeBytes.map(ByteText.short), source: source), action: action, variables: [])
        }
        return PlannedStep(config: StepConfig(id: id, title: title, subtitle: subtitle, file: source.file), items: items)
    }

    public func check(_ context: ActionContext) async -> CheckResult {
        guard HubCache(environment: context.environment).model(repository)?.isComplete == true else { return .needed("not downloaded") }
        return isListed(context) ? .satisfied("downloaded") : .needed("downloaded, but not in llm.yaml yet")
    }

    public func run(_ context: ActionContext) async throws -> ActionOutcome {
        let cache = HubCache(environment: context.environment)
        if cache.model(repository)?.isComplete != true { try await download(context, cache: cache) }
        if !isListed(context) { try list(context) }
        return .done(context.dryRun ? nil : "shawn llm serve \(alias)")
    }

    private func download(_ context: ActionContext, cache: HubCache) async throws {
        let downloader = Self.downloader(environment: context.environment)
        guard downloader != nil || context.dryRun else {
            throw ActionError("mlx-lm is not installed, and it brings the tool that downloads models",
                              hint: "run 'shawn llm setup', or check mlx-lm in the packages step, then try again")
        }
        if let sizeBytes, let free = Self.freeSpace(at: cache.root), free < sizeBytes + Self.reserve {
            throw ActionError("\(title) is \(ByteText.short(sizeBytes)), and the disk has \(ByteText.short(free)) free",
                              hint: "free some space, or pick a smaller model")
        }
        // The human format has progress bars, and TQDM_POSITION=-1 keeps them when the output is not a terminal.
        let command = Command(downloader ?? "hf", ["download", "--format", "human", repository])
            .env(["TQDM_POSITION": "-1", "HF_HUB_DISABLE_UPDATE_CHECK": "1", "HF_HUB_DISABLE_TELEMETRY": "1", "NO_COLOR": "1"])
            .labeled("hf download \(repository)")
            .rewriting { Self.readable($0, isProgress: $1) }
        try await context.runChecked(command)
        guard !context.dryRun else { return }
        guard cache.model(repository)?.isComplete == true else {
            throw ActionError("hf finished, but \(title) is missing weight files in \(PathExpansion.abbreviate(cache.root.path, home: context.environment.home))",
                              hint: "run it again; hf keeps what it already has")
        }
    }

    /// Keeps one of hf's three progress bars, the one that counts toward the model's size, and drops the advice about tokens.
    static func readable(_ line: String, isProgress: Bool) -> String? {
        if line.contains("unauthenticated requests") { return nil }
        guard line.contains("%|") || line.contains("Downloading bytes") || line.contains("Fetching ") else {
            return line.trimmingCharacters(in: .whitespaces).isEmpty ? nil : line
        }
        guard line.hasPrefix("Reconstruct"), let bar = line.lastIndex(of: "|") else { return nil }
        let amount = line[line.index(after: bar)...].split(separator: " ", omittingEmptySubsequences: true).joined(separator: " ")
        return amount.hasPrefix("0.00B / 0.00B") ? nil : "downloaded \(amount)"
    }

    /// Nil when the volume does not say.
    static func freeSpace(at url: URL) -> Int64? {
        var folder = url
        while !FileManager.default.fileExists(atPath: folder.path), folder.path != "/" { folder = folder.deletingLastPathComponent() }
        return (try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?.volumeAvailableCapacityForImportantUsage
    }

    private func isListed(_ context: ActionContext) -> Bool {
        guard addsToLocalFile else { return true }
        return ModelRegistry.load(configRoot: nil, environment: context.environment).model(repository: repository) != nil
    }

    private func list(_ context: ActionContext) throws {
        let file = ModelRegistry.localFile(environment: context.environment)
        let text = try? String(contentsOf: file, encoding: .utf8)
        do {
            let edited = try LocalModelsFile.adding(alias: alias, repository: repository, to: text)
            try context.files.write(Data(edited.utf8), to: file)
        } catch let error as LocalModelsFile.EditError {
            throw ActionError("\(title) is downloaded, but \(PathExpansion.abbreviate(file.path, home: context.environment.home)) was left alone: \(error)")
        }
    }
}
