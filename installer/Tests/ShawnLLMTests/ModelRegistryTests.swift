import ShawnCore
import XCTest
@testable import ShawnLLM

final class ModelRegistryTests: XCTestCase {
    private let shared = """
    defaults:
      context: 131072
      max_output: 16384
    models:
      big:
        hf: mlx-community/Big-4bit
        tags: [coding]
        notes: the good one
      gem:
        backend: lmstudio
        lmstudio: google/gem
        hf: mlx-community/Gem-4bit
        context: 65536
    """

    func testReadsEntriesWithDefaults() throws {
        let registry = ModelRegistry.parse(shared)
        XCTAssertEqual(registry.issues, [])
        XCTAssertEqual(registry.models.map(\.alias), ["big", "gem"])
        let big = try XCTUnwrap(registry.model("big"))
        XCTAssertEqual(big, ModelEntry(alias: "big", hf: "mlx-community/Big-4bit", context: 131_072, maxOutput: 16_384, tags: ["coding"], notes: "the good one"))
        let gem = try XCTUnwrap(registry.model("GEM"))
        XCTAssertEqual(gem.backend, .lmstudio)
        XCTAssertEqual(gem.context, 65_536)
        XCTAssertEqual(gem.usableBackends, [.lmstudio, .mlx, .exo])
        XCTAssertEqual(gem.name(for: .lmstudio), "google/gem")
        XCTAssertEqual(gem.name(for: .mlx), "mlx-community/Gem-4bit")
        XCTAssertEqual(registry.model(repository: "MLX-community/big-4bit")?.alias, "big")
    }

    func testThisMacsFileChangesOnlyWhatItSets() throws {
        let registry = ModelRegistry.parse(shared, local: """
        defaults:
          context: 32768
        models:
          gem:
            context: 16384
          mine:
            hf: someone/Mine-8bit
        """)
        XCTAssertEqual(registry.issues, [])
        XCTAssertEqual(registry.models.map(\.alias), ["big", "gem", "mine"])
        // The lower default reaches the entries that set none.
        XCTAssertEqual(registry.model("big")?.context, 32_768)
        let gem = try XCTUnwrap(registry.model("gem"))
        XCTAssertEqual(gem.context, 16_384)
        XCTAssertEqual(gem.lmstudio, "google/gem")
        XCTAssertFalse(gem.isLocal)
        XCTAssertEqual(registry.model("mine")?.isLocal, true)
    }

    func testReportsMistakesAndKeepsTheRest() {
        let registry = ModelRegistry.parse("""
        models:
          ok:
            hf: a/b
          nothing:
            notes: no name
          typo:
            hf: a/b
            contxt: 1
          bad repo:
            hf: a/b
          wrong:
            hf: not-a-repo
          studio:
            hf: a/b
            backend: lmstudio
          zero:
            hf: a/b
            context: 0
          engine:
            hf: a/b
            backend: ollama
        """)
        let messages = registry.issues.map(\.description)
        XCTAssertTrue(messages.contains("llm/models.yaml:4: error: model 'nothing' needs 'hf' (a Hugging Face repository) or 'lmstudio' (a key from 'lms ls')"), "\(messages)")
        XCTAssertTrue(messages.contains { $0.contains("unknown key 'contxt'. Did you mean 'context'?") })
        XCTAssertTrue(messages.contains { $0.contains("'bad repo' cannot be an alias") })
        XCTAssertTrue(messages.contains { $0.contains("(got 'not-a-repo')") })
        XCTAssertTrue(messages.contains { $0.contains("model 'studio' uses lmstudio, so it needs 'lmstudio'") })
        XCTAssertTrue(messages.contains { $0.contains("'context' must be more than 0") })
        XCTAssertTrue(messages.contains { $0.contains("'backend' must be one of: mlx, lmstudio, exo (got 'ollama')") })
        XCTAssertEqual(registry.models.map(\.alias), ["ok", "typo", "zero", "engine"])
    }

    func testAliasesComeFromTheRepositoryName() {
        let registry = ModelRegistry.parse("models:\n  qwen3-8b-4bit:\n    hf: other/Qwen3-8B-4bit\n")
        XCTAssertEqual(registry.freeAlias(for: "mlx-community/Qwen3-8B-4bit"), "qwen3-8b-4bit-2")
        XCTAssertEqual(registry.freeAlias(for: "mlx-community/Qwen3.5-4B-4bit"), "qwen3.5-4b-4bit")
    }

    // MARK: Adding to this Mac's file

    func testAddsToAFileThatDoesNotExist() throws {
        let text = try LocalModelsFile.adding(alias: "qwen", repository: "mlx-community/Qwen", to: nil)
        XCTAssertTrue(text.hasPrefix("# Local models for this Mac only."))
        XCTAssertTrue(text.hasSuffix("\nmodels:\n  qwen:\n    hf: mlx-community/Qwen\n"), text)
        XCTAssertEqual(ModelRegistry.parse("", local: text).model("qwen")?.hf, "mlx-community/Qwen")
        let twice = try LocalModelsFile.adding(alias: "gem", repository: "mlx-community/Gem", to: text)
        XCTAssertEqual(ModelRegistry.parse("", local: twice).models.map(\.alias), ["qwen", "gem"])
    }

    func testKeepsCommentsOrderAndIndentation() throws {
        let old = """
        models: # mine
            a:
                hf: x/a # the first

            # about b
            b:
                context: 1024

        # sized for a mini
        defaults:
          context: 32768
        """
        XCTAssertEqual(try LocalModelsFile.adding(alias: "c", repository: "x/c", to: old), """
        models: # mine
            a:
                hf: x/a # the first

            # about b
            b:
                context: 1024
            c:
                hf: x/c

        # sized for a mini
        defaults:
          context: 32768

        """)
    }

    func testLeavesAFileItCannotEditAlone() {
        XCTAssertThrowsError(try LocalModelsFile.adding(alias: "c", repository: "x/c", to: "models: {a: {hf: x/a}}\n")) { error in
            XCTAssertEqual("\(error)", "'models:' is written in a way this cannot add to. Add the model by hand: c: {hf: x/c}")
        }
        XCTAssertThrowsError(try LocalModelsFile.adding(alias: "a", repository: "x/a", to: "models:\n  a:\n    hf: x/a\n")) { error in
            XCTAssertEqual("\(error)", "it already has a model called 'a'")
        }
        XCTAssertThrowsError(try LocalModelsFile.adding(alias: "a", repository: "x/a", to: "- list\n"))
        XCTAssertThrowsError(try LocalModelsFile.adding(alias: "a: b", repository: "x/a", to: nil))
    }
}
