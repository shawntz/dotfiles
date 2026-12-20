import Foundation
import ShawnCore

/// A model folder on this disk.
public struct ModelFolder: Equatable, Sendable {
    public var url: URL
    /// The size of its files, with links followed.
    public var sizeBytes: Int64
    /// Every weight file its index names is there.
    public var isComplete: Bool
    public var shape: ModelShape?

    /// Nil when `url` is not a folder.
    public static func read(_ url: URL) -> ModelFolder? {
        let fileManager = FileManager.default
        guard let names = try? fileManager.contentsOfDirectory(atPath: url.path) else { return nil }
        var size: Int64 = 0
        var present: Set<String> = []
        for name in names {
            // The cache keeps its files elsewhere and links to them. A link to a missing file counts as missing.
            let file = url.appendingPathComponent(name).resolvingSymlinksInPath()
            guard let attributes = try? fileManager.attributesOfItem(atPath: file.path), attributes[.type] as? FileAttributeType == .typeRegular else { continue }
            size += (attributes[.size] as? NSNumber)?.int64Value ?? 0
            present.insert(name)
        }
        var weights: Set<String>?
        if let data = fileManager.contents(atPath: url.appendingPathComponent("model.safetensors.index.json").path),
           let index = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let map = index["weight_map"] as? [String: String] {
            weights = Set(map.values)
        }
        let hasWeights = weights.map { $0.isSubset(of: present) } ?? present.contains { $0.hasSuffix(".safetensors") || $0.hasSuffix(".gguf") }
        let config = fileManager.contents(atPath: url.appendingPathComponent("config.json").path)
        return ModelFolder(url: url, sizeBytes: size, isComplete: hasWeights && config != nil, shape: config.flatMap(ModelShape.parse))
    }
}

/// The folder where Hugging Face's tools, and mlx-lm with them, keep downloaded models.
public struct HubCache: Sendable {
    public let root: URL

    public init(root: URL) {
        self.root = root
    }

    /// Follows the same variables as the tools: `HF_HUB_CACHE`, then `HF_HOME`, then `XDG_CACHE_HOME`.
    public init(environment: SystemEnvironment) {
        func folder(_ name: String) -> URL? {
            guard let value = environment.baseEnvironment[name], !value.isEmpty else { return nil }
            return URL(fileURLWithPath: PathExpansion.expandTilde(value, home: environment.home))
        }
        // A sandbox must not see the real cache through a variable of the shell that started it.
        if !environment.isSandbox {
            if let cache = folder("HF_HUB_CACHE") { self.init(root: cache); return }
            if let home = folder("HF_HOME") { self.init(root: home.appendingPathComponent("hub")); return }
            if let caches = folder("XDG_CACHE_HOME") { self.init(root: caches.appendingPathComponent("huggingface/hub")); return }
        }
        self.init(root: environment.home.appendingPathComponent(".cache/huggingface/hub"))
    }

    /// The downloaded model, or nil when none of it is here.
    public func model(_ repository: String) -> ModelFolder? {
        let folder = root.appendingPathComponent("models--" + repository.replacingOccurrences(of: "/", with: "--"))
        let snapshots = folder.appendingPathComponent("snapshots")
        if let revision = try? String(contentsOf: folder.appendingPathComponent("refs/main"), encoding: .utf8),
           let model = ModelFolder.read(snapshots.appendingPathComponent(revision.trimmingCharacters(in: .whitespacesAndNewlines))) {
            return model
        }
        // Downloaded by commit instead of by branch: any complete copy will do.
        let revisions = ((try? FileManager.default.contentsOfDirectory(atPath: snapshots.path)) ?? []).sorted()
        let models = revisions.compactMap { ModelFolder.read(snapshots.appendingPathComponent($0)) }
        return models.first(where: \.isComplete) ?? models.first
    }
}
