import Foundation

/// The parts of a model's `config.json` that decide how much memory its context takes.
public struct ModelShape: Equatable, Sendable {
    /// `qwen3_5`: what mlx-lm looks up to find the code that runs the model.
    public var modelType: String?
    /// The longest context the model was made for.
    public var maxContext: Int?
    /// Bytes one more token of context takes.
    public var bytesPerToken: Int64
    /// Layers that only remember the last `window` tokens: bytes per token, and that window.
    public var windowBytesPerToken: Int64
    public var window: Int

    public init(modelType: String? = nil, maxContext: Int? = nil, bytesPerToken: Int64 = 0, windowBytesPerToken: Int64 = 0, window: Int = 0) {
        self.modelType = modelType
        self.maxContext = maxContext
        self.bytesPerToken = bytesPerToken
        self.windowBytesPerToken = windowBytesPerToken
        self.window = window
    }

    /// Memory for a full context of `tokens`.
    public func contextBytes(_ tokens: Int) -> Int64 {
        bytesPerToken * Int64(tokens) + windowBytesPerToken * Int64(min(tokens, window))
    }

    /// Nil when the file does not describe a language model.
    public static func parse(_ data: Data) -> ModelShape? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        // A model that also reads images keeps its language half in `text_config`.
        let text = root["text_config"] as? [String: Any] ?? root
        func int(_ key: String) -> Int? { (text[key] as? NSNumber)?.intValue ?? (root[key] as? NSNumber)?.intValue }
        guard let layers = int("num_hidden_layers"), layers > 0, let heads = int("num_attention_heads"), heads > 0 else { return nil }

        // Keys and values are kept as 16-bit numbers: two arrays, two bytes each.
        let keyValueHeads = int("num_key_value_heads") ?? heads
        let headSize = int("head_dim") ?? (int("hidden_size") ?? 0) / heads
        var full = Int64(4 * keyValueHeads * headSize)
        let windowed = full
        if let globalHeadSize = int("global_head_dim") {
            full = Int64(4 * (int("num_global_key_value_heads") ?? keyValueHeads) * globalHeadSize)
        }
        if let rank = int("kv_lora_rank"), rank > 0 {
            // DeepSeek and Kimi keep one compressed array instead.
            full = Int64(2 * (rank + (int("qk_rope_head_dim") ?? 0)))
        }

        // The last layers of some models reuse the memory of earlier ones.
        let owning = max(0, layers - (int("num_kv_shared_layers") ?? 0))
        let window = int("sliding_window") ?? 0
        var fullLayers = owning, windowLayers = 0
        if let types = text["layer_types"] as? [String], types.count == layers {
            let owned = types.prefix(owning)
            fullLayers = owned.filter { $0 == "full_attention" }.count
            windowLayers = owned.filter { $0 == "sliding_attention" }.count
            // Other kinds (linear attention, state space) keep a fixed, small state whatever the context is.
        }
        if window <= 0 {
            fullLayers += windowLayers
            windowLayers = 0
        }
        return ModelShape(modelType: root["model_type"] as? String, maxContext: int("max_position_embeddings"),
                          bytesPerToken: full * Int64(fullLayers), windowBytesPerToken: windowed * Int64(windowLayers), window: window)
    }
}

/// Whether a model is likely to run on this Mac.
public enum ModelFit: String, Equatable, Sendable {
    case fits
    /// It should load, but leaves little of the GPU's memory.
    case tight
    case tooBig
    case unknown

    public var label: String {
        switch self {
        case .fits: return "fits"
        case .tight: return "tight"
        case .tooBig: return "too big"
        case .unknown: return "unknown"
        }
    }
}

/// An estimate of the memory a model needs: its weights, a full context, and what the program around them takes.
public struct MemoryEstimate: Equatable, Sendable {
    public var weights: Int64
    public var context: Int64

    /// Buffers and the server itself.
    public static let overhead: Int64 = 1_000_000_000

    public var total: Int64 { weights + context + Self.overhead }

    public init(weights: Int64, context: Int64) {
        self.weights = weights
        self.context = context
    }

    /// Without a `config.json` to read, the context counts as a fifth of the weights.
    public init(weights: Int64, shape: ModelShape?, tokens: Int) {
        self.init(weights: weights, context: shape.map { $0.contextBytes(tokens) } ?? weights / 5)
    }

    /// `alreadyUsed` is what other models hold.
    public func fit(limit: Int64, alreadyUsed: Int64 = 0) -> ModelFit {
        guard limit > 0 else { return .unknown }
        let share = Double(total + alreadyUsed) / Double(limit)
        return share > 1 ? .tooBig : (share > 0.85 ? .tight : .fits)
    }
}

/// Picks how much context to serve.
public enum ContextPlanner {
    /// Below this a coding agent cannot even hold its own instructions.
    public static let floor = 8_192

    public enum Limit: Equatable, Sendable {
        /// The model was not made for more.
        case model
        /// More would not fit in memory.
        case memory
    }

    public struct Choice: Equatable, Sendable {
        public var tokens: Int
        /// What lowered it, if anything did.
        public var limit: Limit?
    }

    /// `wanted`, lowered to the model's maximum, then halved until the estimate fits. It never goes under `floor`
    /// for lack of memory: a model that does not fit even then is the caller's to report.
    public static func choose(wanted: Int, weights: Int64?, shape: ModelShape?, gpuLimit: Int64, alreadyUsed: Int64 = 0) -> Choice {
        var choice = Choice(tokens: wanted, limit: nil)
        if let most = shape?.maxContext, most > 0, most < wanted { choice = Choice(tokens: most, limit: .model) }
        guard let weights, let shape, gpuLimit > 0 else { return choice }
        while choice.tokens > floor,
              MemoryEstimate(weights: weights, shape: shape, tokens: choice.tokens).fit(limit: gpuLimit, alreadyUsed: alreadyUsed) == .tooBig {
            // Halves land on round numbers: 131072, 65536, 32768.
            let half = choice.tokens.nonzeroBitCount == 1 ? choice.tokens / 2 : 1 << (Int.bitWidth - 1 - choice.tokens.leadingZeroBitCount)
            choice = Choice(tokens: max(floor, half), limit: .memory)
        }
        return choice
    }
}
