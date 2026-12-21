import Foundation
import ShawnCore
import ShawnLLM
import XCTest
@testable import ShawnUI

@MainActor
final class ModelPickerTests: XCTestCase {
    private func simulation() throws -> (InstallerModel, TempDirectory) {
        let directory = makeTempDirectory()
        let model = try SnapshotCommand.makeSimulationModel(options: LaunchOptions(), scratch: directory.url, mode: .simulation)
        return (model, directory)
    }

    private func pick(_ repository: String, in model: InstallerModel, _ picked: Bool = true) {
        guard let found = SimulationCatalog.models.first(where: { $0.id == repository }) else { return XCTFail("no \(repository)") }
        model.setPicked(found, picked)
    }

    func testNothingIsPickedAndTheScreenListsWhatThisMacCanRun() async throws {
        let (model, _) = try simulation()
        XCTAssertTrue(model.offersModels)
        XCTAssertTrue(model.pickedModels.isEmpty, "no model downloads unless someone checks it")
        XCTAssertFalse(model.steps.contains { $0.id == ModelChoices.stepID })

        model.showModels()
        XCTAssertEqual(model.phase, .models)
        await model.searchModels("")
        guard case .loaded(let choices, let hidden) = model.modelList else { return XCTFail("\(model.modelList)") }
        XCTAssertEqual(hidden, 2, "Qwen4, which mlx-lm cannot run, and the gated Llama")
        XCTAssertFalse(choices.contains { $0.model.id.contains("Qwen4") || $0.model.isGated })
        XCTAssertEqual(choices.first { $0.model.id.hasSuffix("Qwen3.8-27B-4bit") }?.alias, "qwen-27b", "the simulation's registry has it")
        XCTAssertEqual(choices.first { $0.model.id.hasSuffix("Kimi-K2.5") }?.fit, .tooBig)
        XCTAssertEqual(choices.first { $0.model.id.hasSuffix("Qwen3-4B-4bit") }?.fit, .fits)

        await model.searchModels("coder")
        guard case .loaded(let found, _) = model.modelList else { return XCTFail("\(model.modelList)") }
        XCTAssertEqual(found.map(\.model.name), ["KAT-Coder-V2.5-Dev-OptiQ-4bit"])
        model.closeModels()
        XCTAssertEqual(model.phase, .welcome)
    }

    func testPicksBecomeTheLastStepAndLeaveItWhenUnchecked() throws {
        let (model, _) = try simulation()
        let before = model.enabledItemCount
        pick("mlx-community/Qwen3-4B-4bit", in: model)
        pick("mlx-community/Qwen3.8-27B-4bit", in: model)

        let step = try XCTUnwrap(model.steps.last)
        XCTAssertEqual(step.id, ModelChoices.stepID)
        XCTAssertEqual(step.config.title, "Local models")
        XCTAssertEqual(step.items.map(\.title), ["Qwen3-4B-4bit", "Qwen3.8-27B-4bit"], "in the order they were checked")
        let actions = step.items.compactMap { $0.action as? ModelDownloadAction }
        XCTAssertEqual(actions.map(\.alias), ["qwen3-4b-4bit", "qwen-27b"])
        XCTAssertEqual(actions.map(\.addsToLocalFile), [true, false], "the registry already has the second one")
        XCTAssertEqual(model.enabledItemCount, before + 2)
        XCTAssertEqual(model.pickedModelBytes, 2_260_000_000 + 16_100_000_000)
        XCTAssertNotNil(model.item(step.items[0].id), "the run can find its items")

        pick("mlx-community/Qwen3-4B-4bit", in: model, false)
        XCTAssertEqual(model.steps.last?.items.map(\.title), ["Qwen3.8-27B-4bit"])
        pick("mlx-community/Qwen3.8-27B-4bit", in: model, false)
        XCTAssertFalse(model.steps.contains { $0.id == ModelChoices.stepID })
        XCTAssertEqual(model.enabledItemCount, before)
    }

    func testAPickedModelDownloadsInADryRunWithoutTouchingAnything() async throws {
        let (model, _) = try simulation()
        pick("mlx-community/Qwen3-4B-4bit", in: model)
        // Only the download step, which asks nothing: the other steps ask questions and for the password.
        for step in model.steps where step.id != ModelChoices.stepID { model.setStep(step, enabled: false) }
        XCTAssertEqual(model.enabledItemCount, 1)
        model.start()
        let deadline = Date().addingTimeInterval(30)
        while model.phase == .running, Date() < deadline { try await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.phase, .finished)
        XCTAssertEqual(model.outcome, .success)
        XCTAssertTrue(model.log.entries.contains { $0.text.contains("hf download mlx-community/Qwen3-4B-4bit") },
                      model.log.entries.map(\.text).joined(separator: "\n"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: ModelRegistry.localFile(environment: model.environment).path))
    }

    func testTheRegistrysModelsComeFirstUnlessTheyAreTooBig() {
        let registry = ModelRegistry.parse("""
        models:
          coder:
            hf: mlx-community/KAT-Coder-V2.5-Dev-OptiQ-4bit
          huge:
            hf: mlx-community/Kimi-K2.5
        """)
        let directory = makeTempDirectory()
        let shown = ModelChoices.choices(from: SimulationCatalog.models, support: SimulationCatalog.support, machine: SimulationCatalog.machine,
                                         cache: HubCache(root: directory.url), registry: registry).shown
        XCTAssertEqual(shown.map(\.model.name), ["KAT-Coder-V2.5-Dev-OptiQ-4bit", "Qwen3.8-27B-4bit", "gpt-oss-20b-MXFP4-Q8",
                                                 "Devstral-Small-2-24B-4bit", "Qwen3-4B-4bit", "Kimi-K2.5"], "Kimi is too big, so it keeps its place")
    }

    /// The full list has only the most downloaded models. The registry's are added to it, so they show without a search.
    func testTheFullListAlsoHasTheRegistrysModels() async throws {
        struct Shorter: ModelCatalog {
            func models(matching query: String) async throws -> [HubModel] {
                let all = try await SimulationCatalog().models(matching: query)
                return query.isEmpty ? all.filter { !$0.id.hasSuffix("Qwen3.8-27B-4bit") } : all
            }
            func size(of repository: String) async throws -> Int64 { try await SimulationCatalog().size(of: repository) }
            func shape(of repository: String) async throws -> ModelShape? { nil }
            func supportedModels() async -> MLXSupport? { SimulationCatalog.support }
        }
        let (model, _) = try simulation()
        model.modelCatalog = Shorter()
        model.showModels()
        await model.searchModels("")
        guard case .loaded(let choices, _) = model.modelList else { return XCTFail("\(model.modelList)") }
        XCTAssertEqual(choices.first?.model.id, "mlx-community/Qwen3.8-27B-4bit")
        XCTAssertEqual(choices.first?.alias, "qwen-27b")
        XCTAssertTrue(model.pickedModels.isEmpty, "listed first, but not checked")

        let registry = ModelRegistry.parse("""
        models:
          huge:
            backend: exo
            hf: mlx-community/Kimi-K2.5
            tags: [cluster-only]
          elsewhere:
            hf: lmstudio-community/Other-4bit
          missing:
            hf: mlx-community/Not-There
        """)
        let found = await ModelChoices.registryModels(missingFrom: [], registry: registry, catalog: Shorter())
        XCTAssertEqual(found, [], "not for clusters, not from another owner, and not one Hugging Face lacks")
    }

    func testAConfigWithoutTheRegistryHasNoModelScreen() throws {
        let (model, _) = try makeModel()
        model.modelCatalog = SimulationCatalog()
        XCTAssertFalse(model.offersModels)
        model.showModels()
        XCTAssertNotEqual(model.phase, .models)
    }

    func testDownloadCountsAreShort() {
        XCTAssertEqual(ModelChoices.downloads(1_284_000), "1.3M")
        XCTAssertEqual(ModelChoices.downloads(48_200), "48K")
        XCTAssertEqual(ModelChoices.downloads(730), "730")
    }
}
