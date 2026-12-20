import Foundation
import ShawnCore
import ShawnLLM

/// One row of the Local models screen.
struct ModelChoice: Identifiable, Equatable {
    let model: HubModel
    let fit: ModelFit
    /// Already in this Mac's Hugging Face cache.
    let isDownloaded: Bool
    /// The registry's name for it, when the registry has it.
    let alias: String?

    var id: String { model.id }
}

/// What the Local models screen shows.
enum ModelList: Equatable {
    case notLoaded
    case loading
    /// `hidden` counts the models left out because mlx-lm cannot run them or they need a Hugging Face account.
    case loaded([ModelChoice], hidden: Int)
    case failed(String)
}

/// The rules behind the Local models screen, apart from the screen.
enum ModelChoices {
    static let stepID = "local-models"

    /// The models worth offering, best first, and how many were left out.
    static func choices(from models: [HubModel], support: MLXSupport?, machine: MachineProfile, cache: HubCache,
                        registry: ModelRegistry) -> (shown: [ModelChoice], hidden: Int) {
        var shown: [ModelChoice] = []
        var hidden = 0
        for model in models {
            // A gated model needs a token this installer does not ask for, and an unknown type would not load.
            guard !model.isGated, support?.supports(model.modelType) ?? true else {
                hidden += 1
                continue
            }
            let fit = model.sizeBytes.map {
                MemoryEstimate(weights: $0, shape: nil, tokens: registry.defaults.context).fit(limit: machine.gpuLimitBytes)
            } ?? .unknown
            shown.append(ModelChoice(model: model, fit: fit, isDownloaded: cache.model(model.id)?.isComplete == true,
                                     alias: registry.model(repository: model.id)?.alias))
        }
        return (shown, hidden)
    }

    /// The last step of the plan: one download per picked model. Without picks it has no items, and the plan drops it.
    static func step(for picks: [HubModel], registry: ModelRegistry) -> PlannedStep {
        var taken = Set(registry.models.map(\.alias))
        let downloads = picks.map { model -> ModelDownloadAction in
            if let known = registry.model(repository: model.id) {
                return ModelDownloadAction(repository: model.id, alias: known.alias, addsToLocalFile: false, sizeBytes: model.sizeBytes)
            }
            var alias = ModelRegistry.alias(for: model.id), number = 2
            while taken.contains(alias) {
                alias = "\(ModelRegistry.alias(for: model.id))-\(number)"
                number += 1
            }
            taken.insert(alias)
            return ModelDownloadAction(repository: model.id, alias: alias, addsToLocalFile: true, sizeBytes: model.sizeBytes)
        }
        return ModelDownloadAction.step(id: stepID, title: "Local models", subtitle: "Downloads from Hugging Face's mlx-community", downloads: downloads)
    }

    /// `1.2M`, `48K`, `730`.
    static func downloads(_ count: Int) -> String {
        if count >= 1_000_000 { return String(format: "%.1fM", Double(count) / 1_000_000) }
        if count >= 1_000 { return "\(count / 1_000)K" }
        return String(count)
    }
}
