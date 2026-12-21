import XCTest
@testable import ShawnLLM

final class BenchmarkTests: XCTestCase {
    private func chunk(_ delta: String) -> String { #"data: {"choices":[{"index":0,"delta":\#(delta)}]}"# }

    func testMeasuresTheFirstAndLastTokenAndReadsTheCounts() throws {
        let lines: [(text: String, elapsed: TimeInterval)] = [
            (chunk(#"{"role":"assistant"}"#), 0.05),
            (chunk(#"{"reasoning":"Let me count"}"#), 0.40),
            ("", 0.40),
            (chunk(#"{"content":"1"}"#), 0.45),
            (chunk(#"{"content":"2"}"#), 2.40),
            (#"data: {"choices":[],"usage":{"prompt_tokens":1000,"completion_tokens":100,"prompt_tokens_details":{"cached_tokens":200}}}"#, 2.41),
            ("data: [DONE]", 2.41),
        ]
        let run = try Benchmark.measure(lines).get()
        XCTAssertEqual(run, BenchRun(promptTokens: 1000, cachedTokens: 200, outputTokens: 100, firstToken: 0.40, generation: 2.0, countsFromServer: true))
        XCTAssertEqual(run.prefillRate!, 2000, accuracy: 0.001, "only the 800 tokens the server had to read")
        XCTAssertEqual(run.decodeRate!, 50, accuracy: 0.001)
    }

    func testWithoutCountsTheChunksAreCounted() throws {
        let run = try Benchmark.measure([(chunk(#"{"content":"a"}"#), 1), (chunk(#"{"content":"b"}"#), 2), (chunk(#"{"content":"c"}"#), 3), ("data: [DONE]", 3)]).get()
        XCTAssertEqual(run.outputTokens, 3)
        XCTAssertFalse(run.countsFromServer)
        XCTAssertNil(run.prefillRate)
    }

    func testFailures() {
        XCTAssertEqual(Benchmark.measure([(#"data: {"error":{"message":"model not loaded"}}"#, 0.1)]), .failure(Benchmark.Failure("the server answered with an error: model not loaded")))
        XCTAssertEqual(Benchmark.measure([("data: [DONE]", 0.1)]), .failure(Benchmark.Failure("the reply had no tokens")))
        XCTAssertEqual(Benchmark.measure([(chunk(#"{"content":"a"}"#), 0.1)]), .failure(Benchmark.Failure("the reply stopped before its end")))
    }

    func testPromptsStartWithTheirOwnLineAndGrowWithTheSize() {
        let small = Benchmark.prompt(tokens: 512, nonce: "abc")
        XCTAssertTrue(small.hasPrefix("Benchmark abc. "))
        XCTAssertEqual(small.split(separator: "\n").count, 2 + 23)
        XCTAssertEqual(Benchmark.prompt(tokens: 4096, nonce: "x").split(separator: "\n").count, 2 + 193)
        XCTAssertEqual(Benchmark.median([3, 1, 2]), 2)
        XCTAssertEqual(Benchmark.median([4, 1, 2, 3]), 2.5)
        XCTAssertNil(Benchmark.median([]))
    }
}
