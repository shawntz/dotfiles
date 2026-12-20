import Foundation

/// The coding agents `shawn llm use` points at a local model.
public enum CodingAgent: String, CaseIterable, Sendable {
    case opencode
    case pi

    public var displayName: String {
        switch self {
        case .opencode: return "OpenCode"
        case .pi: return "Pi"
        }
    }
}

/// A model being served, as the agents need to know it.
public struct AgentModel: Sendable, Equatable {
    public var alias: String
    /// Such as `http://127.0.0.1:8080/v1`.
    public var baseURL: String
    /// What requests put in `model`.
    public var apiModel: String
    public var context: Int
    public var maxOutput: Int

    public init(alias: String, baseURL: String, apiModel: String, context: Int, maxOutput: Int) {
        self.alias = alias
        self.baseURL = baseURL
        self.apiModel = apiModel
        self.context = context
        self.maxOutput = maxOutput
    }

    /// The longest reply, at most a quarter of the context so a long reply still leaves room for the conversation.
    public var output: Int { max(1, min(maxOutput, context / 4)) }
}

/// The provider ID both agents get. `shawn llm use` owns everything under it.
public let localProvider = "local"

/// Lowers an agent's compaction settings only for a small context window.
///
/// After compaction an agent keeps a summary plus the most recent tokens. When what it keeps is a large share of the
/// room before compaction starts, the next compaction comes after only a few turns. `use` lowers the kept tokens to a
/// quarter of that room, and leaves the agent's default alone whenever the default fits, as it does with the
/// registry's 131,072-token context.
public enum CompactionFit {
    public static func keep(default value: Int, room: Int) -> Int? {
        let limit = max(1_000, room / 4 / 1_000 * 1_000)
        return value <= limit ? nil : limit
    }
}

// MARK: OpenCode

/// `~/.config/opencode/opencode.json(c)`, in the v2 format OpenCode 2.5 reads.
public enum OpenCodeConfig {
    public static let package = "@opencode/ai/providers/openai-compatible"
    public static let schema = "https://opencode.ai/config.json"
    /// `compaction.keep.tokens` when unset.
    public static let defaultKeep = 15_000

    /// The prompt size at which OpenCode compacts: it keeps 15% of the window free, and at least 16,000 tokens when the
    /// window is 32,000 or more (`calculateCeiling` in OpenCode's session/compaction.ts).
    public static func compactionStart(_ model: AgentModel) -> Int {
        let window = model.context - model.output
        return window - max(window * 15 / 100, window >= 32_000 ? 16_000 : 0)
    }

    /// The `keep.tokens` this model needs, or nil when OpenCode's default fits.
    public static func keepTokens(_ model: AgentModel) -> Int? {
        CompactionFit.keep(default: defaultKeep, room: compactionStart(model))
    }

    /// `compaction.keep.tokens` applies to every model in OpenCode, so `use` remembers what it wrote and what was
    /// there before. A later `use` of a model with a larger window puts the old value back.
    public struct KeepRecord: Codable, Equatable, Sendable {
        public var wrote: Int
        public var before: Int?

        public init(wrote: Int, before: Int?) {
            self.wrote = wrote
            self.before = before
        }
    }

    public struct Result: Equatable, Sendable {
        public var text: JSONCText
        public var record: KeepRecord?
        /// The default model before this change, when it was another one.
        public var previousModel: String?
    }

    public static func apply(_ model: AgentModel, to file: JSONCText, record: KeepRecord?) throws -> Result {
        var text = file
        if text.value == nil { text = try text.setting(["$schema"], to: .string(schema)) }
        let provider = ["providers", localProvider]
        text = try text.setting(provider + ["name"], to: "Local")
        text = try text.setting(provider + ["package"], to: .string(package))
        text = try text.setting(provider + ["settings", "baseURL"], to: .string(model.baseURL))
        let entry: JSONCValue = [
            "modelID": .string(model.apiModel),
            "name": .string(model.alias),
            "capabilities": ["tools": true, "input": ["text"], "output": ["text"]],
            "limit": ["context": .number(Double(model.context)), "input": .number(Double(model.context - model.output)),
                      "output": .number(Double(model.output))],
        ]
        text = try text.setting(provider + ["models"], to: .object([JSONCValue.Member(model.alias, entry)]))

        let reference = "\(localProvider)/\(model.alias)"
        let previous = file.value(at: ["model"])?.string
        text = try text.setting(["model"], to: .string(reference))

        let keepPath = ["compaction", "keep", "tokens"]
        let current = file.value(at: keepPath)?.int
        // The value in the file is the one `use` wrote last time, so `use` may change it again.
        let ours = record.map { $0.wrote == current } ?? false
        var newRecord = ours ? record : nil
        if let needed = keepTokens(model) {
            if current == nil || current! > needed || (ours && current != needed) {
                text = try text.setting(keepPath, to: .number(Double(needed)))
                newRecord = KeepRecord(wrote: needed, before: ours ? record?.before : current)
            }
        } else if ours {
            if let before = record?.before {
                text = try text.setting(keepPath, to: .number(Double(before)))
            } else {
                text = try text.removing(keepPath)
                for path in [["compaction", "keep"], ["compaction"]] where text.value(at: path)?.members?.isEmpty == true {
                    text = try text.removing(path)
                }
            }
            newRecord = nil
        }
        return Result(text: text, record: newRecord, previousModel: previous == reference ? nil : previous)
    }
}

// MARK: Pi

/// Pi's `models.json` and `settings.json` in its agent folder (`~/.pi/agent`, or `$PI_CODING_AGENT_DIR`).
public enum PiConfig {
    public static let schema = "https://pi.dev/schemas/models.schema.json"
    public static let defaultReserve = 16_384
    public static let defaultKeep = 20_000

    /// Per-model compaction settings for `compaction.modelOverrides`, or nil when Pi's defaults fit.
    ///
    /// Pi compacts when fewer than `reserveTokens` are free. Below 49,152 tokens of context the default reserve takes
    /// a third of the window or more, so it drops to the longest reply.
    public static func compaction(_ model: AgentModel) -> JSONCValue? {
        let reserve = model.context < 49_152 ? model.output : nil
        let keep = CompactionFit.keep(default: defaultKeep, room: model.context - (reserve ?? defaultReserve))
        var members: [JSONCValue.Member] = []
        if let reserve { members.append(JSONCValue.Member("reserveTokens", .number(Double(reserve)))) }
        if let keep { members.append(JSONCValue.Member("keepRecentTokens", .number(Double(keep)))) }
        return members.isEmpty ? nil : .object(members)
    }

    public static func applyModels(_ model: AgentModel, to file: JSONCText) throws -> JSONCText {
        var text = file
        if text.value == nil { text = try text.setting(["$schema"], to: .string(schema)) }
        let provider = ["providers", localProvider]
        text = try text.setting(provider + ["name"], to: "Local")
        text = try text.setting(provider + ["baseUrl"], to: .string(model.baseURL))
        text = try text.setting(provider + ["api"], to: "openai-completions")
        // Pi lists a provider's models only when it has a key. Local servers ignore it.
        text = try text.setting(provider + ["apiKey"], to: "local")
        text = try text.setting(provider + ["compat", "maxTokensField"], to: "max_tokens")
        let entry: JSONCValue = [
            "id": .string(model.apiModel),
            "name": .string(model.alias),
            "input": ["text"],
            "contextWindow": .number(Double(model.context)),
            "maxTokens": .number(Double(model.output)),
        ]
        return try text.setting(provider + ["models"], to: [entry])
    }

    public struct SettingsResult: Equatable, Sendable {
        public var text: JSONCText
        /// The default model before this change, as `provider/id`, when it was another one.
        public var previousModel: String?
    }

    public static func applySettings(_ model: AgentModel, to file: JSONCText) throws -> SettingsResult {
        var text = file
        let previousProvider = file.value(at: ["defaultProvider"])?.string
        let previousModel = file.value(at: ["defaultModel"])?.string
        text = try text.setting(["defaultProvider"], to: .string(localProvider))
        text = try text.setting(["defaultModel"], to: .string(model.apiModel))

        let overrides = ["compaction", "modelOverrides"]
        let key = "\(localProvider)/\(model.apiModel)"
        for member in text.value(at: overrides)?.members ?? [] where member.key.hasPrefix("\(localProvider)/") && member.key != key {
            text = try text.removing(overrides + [member.key])
        }
        if let compaction = compaction(model) {
            text = try text.setting(overrides + [key], to: compaction)
        } else {
            text = try text.removing(overrides + [key])
        }
        if text.value(at: overrides)?.members?.isEmpty == true { text = try text.removing(overrides) }
        // Only when removing the overrides emptied it: an empty object the file already had stays.
        if text.value(at: ["compaction"])?.members?.isEmpty == true, file.value(at: ["compaction"])?.members?.isEmpty == false {
            text = try text.removing(["compaction"])
        }

        let before = [previousProvider, previousModel].compactMap { $0 }.joined(separator: "/")
        let changed = previousProvider != localProvider || previousModel != model.apiModel
        return SettingsResult(text: text, previousModel: changed && !before.isEmpty ? before : nil)
    }
}
