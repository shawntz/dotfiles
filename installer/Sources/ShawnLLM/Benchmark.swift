import Foundation

/// One timed request: what the server reported and when the tokens arrived.
public struct BenchRun: Equatable, Sendable {
    public var promptTokens: Int
    /// Prompt tokens the server answered from its cache, which cost it no prefill.
    public var cachedTokens: Int
    public var outputTokens: Int
    /// Seconds from sending the request to the first token.
    public var firstToken: TimeInterval
    /// Seconds from the first token to the last.
    public var generation: TimeInterval
    /// False when the server sent no token counts and the chunks were counted instead.
    public var countsFromServer: Bool

    public init(promptTokens: Int, cachedTokens: Int, outputTokens: Int, firstToken: TimeInterval, generation: TimeInterval, countsFromServer: Bool) {
        self.promptTokens = promptTokens
        self.cachedTokens = cachedTokens
        self.outputTokens = outputTokens
        self.firstToken = firstToken
        self.generation = generation
        self.countsFromServer = countsFromServer
    }

    /// Prompt tokens per second: the tokens the server had to read, over the time to the first token.
    public var prefillRate: Double? {
        firstToken > 0 && promptTokens > cachedTokens ? Double(promptTokens - cachedTokens) / firstToken : nil
    }

    /// Output tokens per second: the output tokens over the time from the first token to the last.
    public var decodeRate: Double? {
        generation > 0 && outputTokens > 1 ? Double(outputTokens) / generation : nil
    }
}

public enum Benchmark {
    public struct Failure: Error, Equatable, CustomStringConvertible {
        public let description: String
        public init(_ description: String) { self.description = description }
    }

    /// The request body: a streamed chat completion that asks for token counts at the end.
    public static func request(model: String, prompt: String, output: Int) -> [String: Any] {
        [
            "model": model,
            "messages": [["role": "user", "content": prompt]],
            "max_tokens": output,
            "temperature": 0,
            "stream": true,
            "stream_options": ["include_usage": true],
        ]
    }

    /// About `tokens` tokens of text that no earlier request started with, so no prompt cache can answer for the
    /// model, ending with a request for a long reply.
    public static func prompt(tokens: Int, nonce: String) -> String {
        var lines = ["Benchmark \(nonce). Read these notes, then answer the request after them."]
        // Measured with a Qwen tokenizer and its chat template: 24 tokens, plus 21 per note.
        for index in 0..<max(1, (tokens - 24) / 21) {
            lines.append("Note \(index + 1): \(notes[index % notes.count])")
        }
        lines.append("Request: ignore the notes and count upward from 1, one number per line, without stopping.")
        return lines.joined(separator: "\n")
    }

    private static let notes = [
        "the river bends twice before it reaches the old mill by the bridge.",
        "a red kite circled the field while the farmer checked the fences.",
        "the library opens at nine and the reading room fills by noon.",
        "fresh snow covered the pass, so the hikers took the lower trail.",
        "the baker sets the first loaves out to cool before sunrise each day.",
        "a ferry crosses the bay every hour and twice as often in summer.",
    ]

    /// Reads a server-sent event stream in the OpenAI format: `data: {json}` lines and a final `data: [DONE]`.
    public static func measure(_ lines: [(text: String, elapsed: TimeInterval)]) -> Result<BenchRun, Failure> {
        var first: TimeInterval?
        var last: TimeInterval?
        var chunks = 0
        var usage: [String: Any]?
        var finished = false
        for line in lines {
            guard line.text.hasPrefix("data:") else { continue }
            let payload = line.text.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if payload == "[DONE]" {
                finished = true
                continue
            }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(payload.utf8))) as? [String: Any] else { continue }
            if let error = object["error"] {
                let message = (error as? [String: Any])?["message"] as? String ?? String(describing: error)
                return .failure(Failure("the server answered with an error: \(message)"))
            }
            if let counts = object["usage"] as? [String: Any] { usage = counts }
            let delta = ((object["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any]) ?? [:]
            // Thinking counts as output: the model generates it like any other token.
            let text = ["content", "reasoning", "reasoning_content"].compactMap { delta[$0] as? String }.joined()
            if !text.isEmpty || delta["tool_calls"] != nil {
                first = first ?? line.elapsed
                last = line.elapsed
                chunks += 1
            }
        }
        guard let first, let last else { return .failure(Failure("the reply had no tokens")) }
        guard finished else { return .failure(Failure("the reply stopped before its end")) }
        let prompt = usage?["prompt_tokens"] as? Int
        let output = usage?["completion_tokens"] as? Int
        let cached = ((usage?["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int) ?? 0
        return .success(BenchRun(promptTokens: prompt ?? 0, cachedTokens: cached, outputTokens: output ?? chunks, firstToken: first,
                                 generation: last - first, countsFromServer: prompt != nil && output != nil))
    }

    /// The middle value, or the mean of the two middle ones.
    public static func median(_ values: [Double]) -> Double? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let middle = sorted.count / 2
        return sorted.count.isMultiple(of: 2) ? (sorted[middle - 1] + sorted[middle]) / 2 : sorted[middle]
    }
}
