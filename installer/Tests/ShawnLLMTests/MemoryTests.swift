import XCTest
@testable import ShawnLLM

/// The shapes below are the numbers in the models' own `config.json` files.
final class MemoryTests: XCTestCase {
    private func shape(_ json: String) throws -> ModelShape { try XCTUnwrap(ModelShape.parse(Data(json.utf8))) }

    func testEveryLayerRemembersEverything() throws {
        // mlx-community/Qwen3-4B-4bit
        let qwen = try shape(#"{"model_type":"qwen3","num_hidden_layers":36,"num_attention_heads":20,"num_key_value_heads":8,"head_dim":128,"max_position_embeddings":40960}"#)
        XCTAssertEqual(qwen.modelType, "qwen3")
        XCTAssertEqual(qwen.maxContext, 40_960)
        XCTAssertEqual(qwen.bytesPerToken, 36 * 8 * 128 * 4)
        XCTAssertEqual(qwen.contextBytes(1000), 147_456_000)
    }

    func testLinearLayersTakeNoContext() throws {
        // mlx-community/Qwen3.8-27B-4bit: 16 of its 64 layers use full attention.
        let types = (0..<64).map { $0 % 4 == 3 ? "\"full_attention\"" : "\"linear_attention\"" }.joined(separator: ",")
        let qwen = try shape(#"{"model_type":"qwen3_5","text_config":{"num_hidden_layers":64,"num_attention_heads":24,"num_key_value_heads":4,"head_dim":256,"max_position_embeddings":262144,"layer_types":[\#(types)]}}"#)
        XCTAssertEqual(qwen.modelType, "qwen3_5")
        XCTAssertEqual(qwen.bytesPerToken, 16 * 4 * 256 * 4)
        XCTAssertEqual(qwen.windowBytesPerToken, 0)
    }

    func testSlidingLayersStopAtTheirWindowAndSharedLayersAreFree() throws {
        // Gemma 4's layout in small: six layers, the last two reuse earlier ones, and full layers have larger heads.
        let gemma = try shape(#"""
        {"model_type":"gemma4","text_config":{"num_hidden_layers":6,"num_attention_heads":8,"num_key_value_heads":2,"head_dim":256,
        "global_head_dim":512,"sliding_window":512,"num_kv_shared_layers":2,"max_position_embeddings":131072,
        "layer_types":["sliding_attention","sliding_attention","sliding_attention","full_attention","sliding_attention","full_attention"]}}
        """#)
        XCTAssertEqual(gemma.bytesPerToken, 4 * 2 * 512)
        XCTAssertEqual(gemma.windowBytesPerToken, 3 * 4 * 2 * 256)
        XCTAssertEqual(gemma.contextBytes(100_000), 4096 * 100_000 + 6144 * 512)
        XCTAssertEqual(gemma.contextBytes(100), 4096 * 100 + 6144 * 100)
    }

    func testCompressedContext() throws {
        // Kimi K2.5 keeps one compressed array per layer.
        let kimi = try shape(#"{"model_type":"kimi_k25","text_config":{"num_hidden_layers":61,"num_attention_heads":64,"num_key_value_heads":64,"hidden_size":7168,"kv_lora_rank":512,"qk_rope_head_dim":64,"max_position_embeddings":262144}}"#)
        XCTAssertEqual(kimi.bytesPerToken, 61 * 2 * 576)
    }

    func testNotALanguageModel() {
        XCTAssertNil(ModelShape.parse(Data(#"{"model_type":"whisper"}"#.utf8)))
        XCTAssertNil(ModelShape.parse(Data("nonsense".utf8)))
    }

    func testFit() {
        let limit: Int64 = 20_000_000_000
        XCTAssertEqual(MemoryEstimate(weights: 10_000_000_000, context: 1_000_000_000).fit(limit: limit), .fits)
        XCTAssertEqual(MemoryEstimate(weights: 17_000_000_000, context: 0).fit(limit: limit), .tight)
        XCTAssertEqual(MemoryEstimate(weights: 19_500_000_000, context: 0).fit(limit: limit), .tooBig)
        XCTAssertEqual(MemoryEstimate(weights: 10_000_000_000, context: 0).fit(limit: limit, alreadyUsed: 10_000_000_000), .tooBig)
        XCTAssertEqual(MemoryEstimate(weights: 1, context: 0).fit(limit: 0), .unknown)
        // With nothing to read the context from, it counts as a fifth of the weights.
        XCTAssertEqual(MemoryEstimate(weights: 5_000, shape: nil, tokens: 131_072).context, 1_000)
    }

    func testContextIsLoweredToTheModelThenToTheMemory() {
        let shape = ModelShape(maxContext: 262_144, bytesPerToken: 32_768)
        let gigabyte: Int64 = 1_000_000_000
        func choose(_ wanted: Int, _ weights: Int64, _ limit: Int64, used: Int64 = 0) -> ContextPlanner.Choice {
            ContextPlanner.choose(wanted: wanted, weights: weights * gigabyte, shape: shape, gpuLimit: limit * gigabyte, alreadyUsed: used * gigabyte)
        }
        XCTAssertEqual(choose(131_072, 3, 100), .init(tokens: 131_072, limit: nil))
        XCTAssertEqual(choose(1_000_000, 3, 100), .init(tokens: 262_144, limit: .model))
        // 131072 tokens take 4.3 GB here, 65536 take 2.1 GB.
        XCTAssertEqual(choose(131_072, 3, 7), .init(tokens: 65_536, limit: .memory))
        XCTAssertEqual(choose(100_000, 3, 7), .init(tokens: 65_536, limit: .memory))
        XCTAssertEqual(choose(131_072, 3, 12, used: 5), .init(tokens: 65_536, limit: .memory))
        XCTAssertEqual(choose(131_072, 50, 7), .init(tokens: ContextPlanner.floor, limit: .memory))
        // Unknown sizes change nothing.
        XCTAssertEqual(ContextPlanner.choose(wanted: 131_072, weights: nil, shape: nil, gpuLimit: 1), .init(tokens: 131_072, limit: nil))
    }

    func testThisMac() {
        let machine = MachineProfile.current()
        XCTAssertGreaterThan(machine.memoryBytes, 1_000_000_000)
        XCTAssertGreaterThan(machine.gpuLimitBytes, 0)
        XCTAssertLessThanOrEqual(machine.gpuLimitBytes, machine.memoryBytes)
        XCTAssertFalse(machine.chip.isEmpty)
    }

    func testByteText() {
        XCTAssertEqual(ByteText.short(3_034_300_695), "3.0 GB")
        XCTAssertEqual(ByteText.short(657_623_576_103), "658 GB")
        XCTAssertEqual(ByteText.short(99_970_000_000), "100 GB")
        XCTAssertEqual(ByteText.short(335_450_584), "335 MB")
        XCTAssertEqual(ByteText.short(1_200_000_000_000), "1.2 TB")
        XCTAssertEqual(ByteText.memory(25_769_803_776), "24 GB")
    }
}
