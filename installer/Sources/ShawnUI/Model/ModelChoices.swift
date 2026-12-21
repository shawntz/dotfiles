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

    /// The models worth offering, best first, and how many were left out. The registry's models come first when they
    /// fit this Mac, as somebody picked them for it; the rest keep their order.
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
        let isSuggested = { (choice: ModelChoice) in choice.alias != nil && choice.fit != .tooBig }
        return (shown.filter(isSuggested) + shown.filter { !isSuggested($0) }, hidden)
    }

    /// The registry's mlx-community models that `listed` leaves out, as the catalog describes them. The full list
    /// holds only the most downloaded models, and the registry's picks for this Mac should show without a search.
    static func registryModels(missingFrom listed: [HubModel], registry: ModelRegistry, catalog: any ModelCatalog) async -> [HubModel] {
        var have = Set(listed.map { $0.id.lowercased() })
        var found: [HubModel] = []
        let owner = HuggingFaceCatalog.organization.lowercased() + "/"
        for entry in registry.models where !entry.isClusterOnly {
            guard let repository = entry.hf?.lowercased(), repository.hasPrefix(owner), !have.contains(repository) else { continue }
            let matches = (try? await catalog.models(matching: String(repository.dropFirst(owner.count)))) ?? []
            guard let model = matches.first(where: { $0.id.lowercased() == repository }) else { continue }
            found.append(model)
            have.insert(repository)
        }
        return found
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
