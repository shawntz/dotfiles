import ShawnCore
import XCTest
@testable import ShawnLLM

final class HubTests: XCTestCase {
    // MARK: The list

    func testListKeepsModelsThatChat() throws {
        let models = try HuggingFaceCatalog.decodeList(Data(#"""
        [{"id":"mlx-community/Qwen3.8-27B-4bit","downloads":2003143,"pipeline_tag":"image-text-to-text","library_name":"mlx","gated":false,
          "lastModified":"2026-11-11T08:00:00.000Z","safetensors":{"parameters":{"U32":1},"total":1,"totalFileSize":16054759630},
          "config":{"model_type":"qwen3_5","tokenizer_config":{"chat_template":"{{x}}"}}},
         {"id":"mlx-community/whisper-large-v3-turbo","downloads":9,"pipeline_tag":"automatic-speech-recognition","gated":false},
         {"id":"mlx-community/Qwen3.5-4B-4bit","downloads":8,"pipeline_tag":null,"gated":"auto","config":{"model_type":"qwen3_5","chat_template_jinja":"x"}},
         {"id":"mlx-community/Qwen3-ASR-0.6B-8bit","downloads":7,"library_name":"mlx-audio","config":{"model_type":"qwen3_asr","tokenizer_config":{}}},
         {"id":"mlx-community/gemma-3-27b-it-4bit","pipeline_tag":"image-text-to-text","safetensors":null,"config":{"tokenizer_config":{"chat_template":[{"name":"default"}]}}}]
        """#.utf8))
        XCTAssertEqual(models, [
            HubModel(id: "mlx-community/Qwen3.8-27B-4bit", downloads: 2_003_143, sizeBytes: 16_054_759_630, modelType: "qwen3_5", updated: "2026-11-11"),
            HubModel(id: "mlx-community/Qwen3.5-4B-4bit", downloads: 8, modelType: "qwen3_5", isGated: true),
            HubModel(id: "mlx-community/gemma-3-27b-it-4bit"),
        ])
        XCTAssertEqual(models[0].name, "Qwen3.8-27B-4bit")
        XCTAssertThrowsError(try HuggingFaceCatalog.decodeList(Data(#"{"error":"x"}"#.utf8)))
    }

    func testSearchAsksForTheRightPage() async throws {
        let directory = TempDirectory()
        let transport = FakeTransport()
        transport.answer("huggingface.co", "[]")
        let catalog = HuggingFaceCatalog(transport: transport, environment: directory.environment)
        _ = try await catalog.models(matching: " qwen & co ")
        let url = try XCTUnwrap(transport.urls.first?.absoluteString)
        XCTAssertTrue(url.hasPrefix("https://huggingface.co/api/models?author=mlx-community&sort=downloads&direction=-1&limit=200&search=qwen%20%26%20co&expand%5B%5D=downloads"), url)
        XCTAssertFalse(HuggingFaceCatalog.listURL(matching: "").absoluteString.contains("search="))
    }

    func testProblemsAreSentences() async {
        let directory = TempDirectory()
        let transport = FakeTransport()
        let catalog = HuggingFaceCatalog(transport: transport, environment: directory.environment)
        func message(_ body: () async throws -> Void) async -> String {
            do { try await body(); return "no error" } catch { return "\(error)" }
        }
        var text = await message { _ = try await catalog.models(matching: "") }
        XCTAssertEqual(text, "could not reach huggingface.co")
        transport.answer("huggingface.co", status: 429)
        text = await message { _ = try await catalog.size(of: "a/b") }
        XCTAssertEqual(text, "huggingface.co is turning requests away for now; try again in a few minutes")
        text = await message { _ = try await catalog.shape(of: "../../etc") }
        XCTAssertEqual(text, "'../../etc' is not a Hugging Face repository")
        XCTAssertEqual(transport.urls.count, 2)
    }

    func testSizeAddsUpTheFiles() async throws {
        let directory = TempDirectory()
        let transport = FakeTransport()
        transport.answer("/api/models/a/b/tree/main", #"[{"path":"x","size":10},{"path":"folder","type":"directory","size":0},{"path":"y","size":32}]"#)
        let size = try await HuggingFaceCatalog(transport: transport, environment: directory.environment).size(of: "a/b")
        XCTAssertEqual(size, 42)
    }

    // MARK: What mlx-lm can run

    private let utilities = """
    MODEL_REMAPPING = {
        "mistral": "llama",
        "gemma4_unified": "gemma4",  # a comment
        "gone": "missing",
    }

    OTHER = {"nope": "llama"}
    """

    func testSupportComesFromTheInstalledCopyFirst() async throws {
        let directory = TempDirectory()
        let environment = directory.environment
        let transport = FakeTransport()
        let package = "homebrew/opt/mlx-lm/libexec/lib/python3.15/site-packages/mlx_lm"
        for name in ["llama.py", "gemma4.py", "__init__.py", "notes.txt"] { directory.write("\(package)/models/\(name)", "") }
        directory.write("\(package)/utils.py", utilities)
        let found = await HuggingFaceCatalog(transport: transport, environment: environment).supportedModels()
        let support = try XCTUnwrap(found)
        XCTAssertEqual(support.types, ["llama", "gemma4", "mistral", "gemma4_unified"])
        XCTAssertTrue(support.supports("mistral"))
        XCTAssertFalse(support.supports("qwen4_moe"))
        XCTAssertTrue(support.supports(nil))
        XCTAssertEqual(transport.urls, [])
    }

    func testSupportComesFromTheVersionHomebrewWouldInstall() async throws {
        let directory = TempDirectory()
        let transport = FakeTransport()
        transport.answer("formulae.brew.sh", #"{"versions":{"stable":"0.32.2"}}"#)
        transport.answer("contents/mlx_lm/models?ref=v0.32.2", #"[{"name":"llama.py"},{"name":"gemma4.py"}]"#)
        transport.answer("/v0.32.2/mlx_lm/utils.py", utilities)
        let catalog = HuggingFaceCatalog(transport: transport, environment: directory.environment)
        let support = await catalog.supportedModels()
        XCTAssertEqual(support?.types, ["llama", "gemma4", "mistral", "gemma4_unified"])
        let offline = await HuggingFaceCatalog(transport: FakeTransport(), environment: directory.environment).supportedModels()
        XCTAssertNil(offline)
    }

    // MARK: What is downloaded

    /// Lays a model out the way `hf` does: files in `blobs`, links to them in the snapshot.
    @discardableResult
    private func cacheModel(_ repository: String, files: [String: String], in directory: TempDirectory, revision: String = "abc", ref: Bool = true) -> URL {
        let base = "home/.cache/huggingface/hub"
        let folder = "\(base)/models--" + repository.replacingOccurrences(of: "/", with: "--")
        for (index, (name, text)) in files.sorted(by: { $0.key < $1.key }).enumerated() {
            let blob = directory.write("\(base)/blobs/\(revision)-\(index)", text)
            let link = directory.url.appendingPathComponent("\(folder)/snapshots/\(revision)/\(name)")
            try! FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
            try! FileManager.default.createSymbolicLink(at: link, withDestinationURL: blob)
        }
        if ref { directory.write("\(folder)/refs/main", revision) }
        return directory.url.appendingPathComponent(folder)
    }

    private let config = #"{"model_type":"qwen3","num_hidden_layers":1,"num_attention_heads":1,"head_dim":1,"max_position_embeddings":10}"#

    func testReadsTheCacheThroughItsLinks() throws {
        let directory = TempDirectory()
        let cache = HubCache(environment: directory.environment)
        XCTAssertNil(cache.model("a/b"))
        cacheModel("a/b", files: ["config.json": config, "model.safetensors": "weights"], in: directory)
        let model = try XCTUnwrap(cache.model("a/b"))
        XCTAssertTrue(model.isComplete)
        XCTAssertEqual(model.sizeBytes, Int64(config.utf8.count + 7))
        XCTAssertEqual(model.shape?.maxContext, 10)
    }

    func testAMissingWeightFileIsNotComplete() throws {
        let directory = TempDirectory()
        let index = #"{"weight_map":{"a":"model-1.safetensors","b":"model-2.safetensors"}}"#
        cacheModel("a/b", files: ["config.json": config, "model-1.safetensors": "x", "model.safetensors.index.json": index], in: directory)
        let cache = HubCache(environment: directory.environment)
        XCTAssertEqual(cache.model("a/b")?.isComplete, false)
        // Another revision that is whole wins when no branch says which one to use.
        cacheModel("c/d", files: ["config.json": config, "model-1.safetensors": "x", "model.safetensors.index.json": index], in: directory, revision: "1", ref: false)
        cacheModel("c/d", files: ["config.json": config, "model.safetensors": "x"], in: directory, revision: "2", ref: false)
        XCTAssertEqual(cache.model("c/d")?.isComplete, true)
    }

    func testCacheFollowsTheToolsVariables() {
        let directory = TempDirectory()
        var environment = directory.environment
        environment.baseEnvironment["HF_HOME"] = "/elsewhere"
        XCTAssertEqual(HubCache(environment: environment).root.path, environment.home.appendingPathComponent(".cache/huggingface/hub").path)
        environment.isSandbox = false
        XCTAssertEqual(HubCache(environment: environment).root.path, "/elsewhere/hub")
        environment.baseEnvironment["HF_HUB_CACHE"] = "~/hub"
        XCTAssertEqual(HubCache(environment: environment).root.path, environment.home.appendingPathComponent("hub").path)
    }
}
