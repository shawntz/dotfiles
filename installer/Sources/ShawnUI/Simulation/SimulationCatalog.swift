import Foundation
import ShawnLLM

/// The Local models screen of the simulation and of snapshots: a fixed list, and never the network.
struct SimulationCatalog: ModelCatalog {
    static let models: [HubModel] = [
        HubModel(id: "mlx-community/Qwen3.8-27B-4bit", downloads: 1_284_000, sizeBytes: 16_100_000_000, modelType: "qwen3_5"),
        HubModel(id: "mlx-community/gpt-oss-20b-MXFP4-Q8", downloads: 912_000, sizeBytes: 12_100_000_000, modelType: "gpt_oss"),
        HubModel(id: "mlx-community/KAT-Coder-V2.5-Dev-OptiQ-4bit", downloads: 401_000, sizeBytes: 21_900_000_000, modelType: "qwen3_5_moe"),
        HubModel(id: "mlx-community/Devstral-Small-2-24B-4bit", downloads: 233_000, sizeBytes: 13_300_000_000, modelType: "mistral3"),
        HubModel(id: "mlx-community/Qwen3-4B-4bit", downloads: 188_000, sizeBytes: 2_260_000_000, modelType: "qwen3"),
        HubModel(id: "mlx-community/Kimi-K2.5", downloads: 96_000, sizeBytes: 658_000_000_000, modelType: "kimi_k25"),
        HubModel(id: "mlx-community/Qwen4-35B-A3B-4bit", downloads: 1_910_000, sizeBytes: 19_700_000_000, modelType: "qwen4_moe"),
        HubModel(id: "mlx-community/Llama-5-8B-Instruct-4bit", downloads: 75_000, sizeBytes: 4_500_000_000, modelType: "llama", isGated: true),
    ]

    /// Everything in the list except Qwen4, which shows how a model mlx-lm cannot run yet is left out.
    static let support = MLXSupport(types: ["qwen3", "qwen3_5", "qwen3_5_moe", "gpt_oss", "mistral3", "kimi_k25", "llama"])

    /// The Mac Studio the installer is mostly for: an M2 Ultra with 64 GB, of which the GPU can use 48 GB.
    static let machine = MachineProfile(chip: "Apple M2 Ultra", model: "Mac14,14", memoryBytes: 64 << 30, gpuLimitBytes: 48 << 30)

    func models(matching query: String) async throws -> [HubModel] {
        let query = query.trimmingCharacters(in: .whitespaces).lowercased()
        return query.isEmpty ? Self.models : Self.models.filter { $0.id.lowercased().contains(query) }
    }

    func size(of repository: String) async throws -> Int64 {
        guard let size = Self.models.first(where: { $0.id == repository })?.sizeBytes else { throw CatalogError("there is no \(repository) in the simulation") }
        return size
    }

    func shape(of repository: String) async throws -> ModelShape? { nil }
    func supportedModels() async -> MLXSupport? { Self.support }
}
