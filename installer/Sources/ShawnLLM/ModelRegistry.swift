import Foundation
import ShawnCore

/// A program that can serve a model on this Mac.
public enum ModelBackend: String, CaseIterable, Sendable {
    case mlx
    case lmstudio
    case exo

    public var displayName: String {
        switch self {
        case .mlx: return "mlx_lm.server"
        case .lmstudio: return "LM Studio"
        case .exo: return "exo"
        }
    }

    /// The port each one uses when nobody picks another.
    public var defaultPort: Int {
        switch self {
        case .mlx: return 8080
        case .lmstudio: return 1234
        case .exo: return 52415
        }
    }
}

/// One model: an entry of `models:` in `llm/models.yaml`, with this Mac's own `llm.yaml` laid over it.
public struct ModelEntry: Equatable, Sendable {
    /// What you type: `shawn llm serve <alias>`.
    public var alias: String
    /// The Hugging Face repository, `owner/name`.
    public var hf: String?
    /// The model's key in LM Studio, as `lms ls` prints it.
    public var lmstudio: String?
    public var backend: ModelBackend
    /// Tokens of context to ask for. The model's own maximum and this Mac's memory can lower it.
    public var context: Int
    /// The longest reply, in tokens.
    public var maxOutput: Int
    public var tags: [String]
    public var notes: String?
    /// True for an entry that only this Mac's `llm.yaml` has.
    public var isLocal: Bool

    public init(alias: String, hf: String? = nil, lmstudio: String? = nil, backend: ModelBackend = .mlx,
                context: Int = ModelRegistry.Defaults().context, maxOutput: Int = ModelRegistry.Defaults().maxOutput,
                tags: [String] = [], notes: String? = nil, isLocal: Bool = false) {
        self.alias = alias
        self.hf = hf
        self.lmstudio = lmstudio
        self.backend = backend
        self.context = context
        self.maxOutput = maxOutput
        self.tags = tags
        self.notes = notes
        self.isLocal = isLocal
    }

    /// Too large for one Mac: only a cluster can serve it.
    public var isClusterOnly: Bool { tags.contains(Self.clusterOnlyTag) }
    public static let clusterOnlyTag = "cluster-only"

    /// What `backend` calls this model, or nil when the entry does not say.
    public func name(for backend: ModelBackend) -> String? {
        switch backend {
        case .mlx, .exo: return hf
        case .lmstudio: return lmstudio
        }
    }

    /// The backends the entry names a model for, its own first.
    public var usableBackends: [ModelBackend] {
        ([backend] + ModelBackend.allCases.filter { $0 != backend }).filter { name(for: $0) != nil }
    }
}

/// The models `shawn llm` knows: `llm/models.yaml` in the config, then `~/.config/shawn/llm.yaml` on this Mac.
///
/// Both files have the same two keys, `defaults:` and `models:`. An entry in the second file that names an alias
/// from the first one changes only the keys it sets. Any other entry is a model of this Mac's own.
public struct ModelRegistry: Equatable, Sendable {
    public struct Defaults: Equatable, Sendable {
        /// Sized for a Mac with plenty of memory. `serve` lowers it on one without.
        public var context = 131_072
        public var maxOutput = 16_384

        public init() {}
    }

    public var defaults: Defaults
    public var models: [ModelEntry]
    public var issues: [ConfigIssue]

    public init(defaults: Defaults = Defaults(), models: [ModelEntry] = [], issues: [ConfigIssue] = []) {
        self.defaults = defaults
        self.models = models
        self.issues = issues
    }

    /// Relative to the config directory.
    public static let fileName = "llm/models.yaml"

    /// This Mac's own file. It is outside the repository, so git never sees it.
    public static func localFile(environment: SystemEnvironment) -> URL {
        environment.home.appendingPathComponent(".config/shawn/llm.yaml")
    }

    public var hasErrors: Bool { issues.contains { $0.severity == .error } }

    public func model(_ alias: String) -> ModelEntry? {
        models.first { $0.alias == alias } ?? models.first { $0.alias.lowercased() == alias.lowercased() }
    }

    /// The entry for a Hugging Face repository.
    public func model(repository: String) -> ModelEntry? {
        models.first { $0.hf?.lowercased() == repository.lowercased() }
    }

    // MARK: Loading

    /// Entries with mistakes are left out and reported in `issues`; the rest still work.
    public static func load(configRoot: URL?, environment: SystemEnvironment) -> ModelRegistry {
        let collector = IssueCollector()
        var layers: [Layer] = []
        if let configRoot {
            let file = configRoot.appendingPathComponent(fileName)
            if let layer = Layer.read(file, displayName: fileName, isLocal: false, collector: collector) { layers.append(layer) }
        }
        let local = localFile(environment: environment)
        let shown = PathExpansion.abbreviate(local.path, home: environment.home)
        if let layer = Layer.read(local, displayName: shown, isLocal: true, collector: collector) { layers.append(layer) }
        return merge(layers, collector: collector)
    }

    /// For tests, and for checking text before it is written.
    public static func parse(_ text: String, local: String? = nil) -> ModelRegistry {
        let collector = IssueCollector()
        var layers: [Layer] = []
        for (text, name, isLocal) in [(text, fileName, false), (local ?? "", "~/.config/shawn/llm.yaml", true)] {
            do {
                if let layer = Layer.parse(try YAML.parse(text, file: name), displayName: name, isLocal: isLocal, collector: collector) { layers.append(layer) }
            } catch {
                collector.add(.error("\(error)", at: SourceRef(file: name)))
            }
        }
        return merge(layers, collector: collector)
    }

    /// Letters, digits, dots, dashes and underscores, starting with a letter or digit, so an alias never needs quotes.
    public static func isValidAlias(_ text: String) -> Bool {
        text.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil
    }

    /// `owner/name`, as Hugging Face allows it.
    public static func isValidRepository(_ text: String) -> Bool {
        text.range(of: "^[A-Za-z0-9][A-Za-z0-9._-]*/[A-Za-z0-9][A-Za-z0-9._-]*$", options: .regularExpression) != nil
    }

    /// The alias a repository gets when nobody picks one: its name in lowercase, with a number when that is taken.
    /// `qwen3-8b-4bit` for `mlx-community/Qwen3-8B-4bit`.
    public static func alias(for repository: String) -> String {
        (repository.split(separator: "/").last.map(String.init) ?? repository).lowercased()
    }

    public func freeAlias(for repository: String) -> String {
        let name = Self.alias(for: repository)
        var alias = name
        var number = 2
        while model(alias) != nil {
            alias = "\(name)-\(number)"
            number += 1
        }
        return alias
    }

    private struct Fields {
        var hf: String?
        var lmstudio: String?
        var backend: ModelBackend?
        var context: Int?
        var maxOutput: Int?
        var tags: [String]?
        var notes: String?
    }

    private struct Layer {
        var isLocal: Bool
        var context: Int?
        var maxOutput: Int?
        var models: [(alias: String, fields: Fields, source: SourceRef)] = []

        static func read(_ file: URL, displayName: String, isLocal: Bool, collector: IssueCollector) -> Layer? {
            guard FileManager.default.fileExists(atPath: file.path) else { return nil }
            do {
                return parse(try YAML.parseFile(file, displayName: displayName), displayName: displayName, isLocal: isLocal, collector: collector)
            } catch {
                collector.add(.error("\(error)", at: SourceRef(file: displayName)))
                return nil
            }
        }

        static func parse(_ value: YAMLValue?, displayName: String, isLocal: Bool, collector: IssueCollector) -> Layer? {
            guard let value, !value.isNull else { return nil }
            let source = SourceRef(file: displayName)
            guard let map = value.map else {
                collector.add(.error("the file must be a mapping with 'defaults:' and 'models:', not a \(value.typeName)", at: source))
                return nil
            }
            var layer = Layer(isLocal: isLocal)
            let top = MapReader(map: map, source: source, context: "models", collector: collector)
            if let defaults = top.reader("defaults") {
                layer.context = positive("context", defaults)
                layer.maxOutput = positive("max_output", defaults)
                defaults.finish()
            }
            if let models = top.value("models"), !models.isNull {
                guard let entries = models.map?.entries else {
                    top.error("'models' must be a mapping from alias to model, not a \(models.typeName)", key: "models")
                    top.finish()
                    return layer
                }
                for entry in entries {
                    let place = SourceRef(file: displayName, line: entry.line)
                    guard ModelRegistry.isValidAlias(entry.key) else {
                        collector.add(.error("'\(entry.key)' cannot be an alias. Use letters, digits, dots, dashes and underscores", at: place))
                        continue
                    }
                    guard let map = entry.value.map else {
                        collector.add(.error("model '\(entry.key)' must be a mapping with 'hf' or 'lmstudio', not a \(entry.value.typeName)", at: place))
                        continue
                    }
                    let reader = MapReader(map: map, source: place, context: "model '\(entry.key)'", collector: collector)
                    layer.models.append((entry.key, fields(reader), place))
                    reader.finish()
                }
            }
            top.finish()
            return layer
        }

        private static func fields(_ reader: MapReader) -> Fields {
            var fields = Fields()
            if let repository = reader.string("hf") {
                if ModelRegistry.isValidRepository(repository) {
                    fields.hf = repository
                } else {
                    reader.error("'hf' must be a Hugging Face repository such as mlx-community/Qwen3-8B-4bit (got '\(repository)')", key: "hf")
                }
            }
            fields.lmstudio = reader.string("lmstudio")
            if reader.has("backend") {
                fields.backend = ModelBackend(rawValue: reader.oneOf("backend", ModelBackend.allCases.map(\.rawValue), default: ""))
            }
            fields.context = positive("context", reader)
            fields.maxOutput = positive("max_output", reader)
            if reader.has("tags") { fields.tags = reader.stringList("tags") }
            fields.notes = reader.string("notes")
            return fields
        }

        private static func positive(_ key: String, _ reader: MapReader) -> Int? {
            guard let number = reader.int(key) else { return nil }
            guard number > 0 else {
                reader.error("'\(key)' must be more than 0", key: key)
                return nil
            }
            return number
        }
    }

    private static func merge(_ layers: [Layer], collector: IssueCollector) -> ModelRegistry {
        var defaults = Defaults()
        for layer in layers {
            if let context = layer.context { defaults.context = context }
            if let maxOutput = layer.maxOutput { defaults.maxOutput = maxOutput }
        }
        var order: [String] = []
        var merged: [String: (fields: Fields, source: SourceRef, isLocal: Bool)] = [:]
        for layer in layers {
            for (alias, fields, source) in layer.models {
                guard var existing = merged[alias] else {
                    order.append(alias)
                    merged[alias] = (fields, source, layer.isLocal)
                    continue
                }
                existing.fields.hf = fields.hf ?? existing.fields.hf
                existing.fields.lmstudio = fields.lmstudio ?? existing.fields.lmstudio
                existing.fields.backend = fields.backend ?? existing.fields.backend
                existing.fields.context = fields.context ?? existing.fields.context
                existing.fields.maxOutput = fields.maxOutput ?? existing.fields.maxOutput
                existing.fields.tags = fields.tags ?? existing.fields.tags
                existing.fields.notes = fields.notes ?? existing.fields.notes
                merged[alias] = existing
            }
        }
        var models: [ModelEntry] = []
        for alias in order {
            guard let (fields, source, isLocal) = merged[alias] else { continue }
            let backend = fields.backend ?? (fields.hf != nil ? .mlx : .lmstudio)
            let entry = ModelEntry(alias: alias, hf: fields.hf, lmstudio: fields.lmstudio, backend: backend,
                                   context: fields.context ?? defaults.context, maxOutput: fields.maxOutput ?? defaults.maxOutput,
                                   tags: fields.tags ?? [], notes: fields.notes, isLocal: isLocal)
            guard entry.hf != nil || entry.lmstudio != nil else {
                collector.add(.error("model '\(alias)' needs 'hf' (a Hugging Face repository) or 'lmstudio' (a key from 'lms ls')", at: source))
                continue
            }
            guard entry.name(for: backend) != nil else {
                let key = backend == .lmstudio ? "lmstudio" : "hf"
                collector.add(.error("model '\(alias)' uses \(backend.rawValue), so it needs '\(key)'", at: source))
                continue
            }
            models.append(entry)
        }
        return ModelRegistry(defaults: defaults, models: models, issues: collector.issues)
    }
}
