import Foundation
import ShawnCore
import ShawnSync

/// A model on Hugging Face, as its list describes it.
public struct HubModel: Equatable, Sendable, Identifiable {
    /// `mlx-community/Qwen3-8B-4bit`.
    public var id: String
    public var downloads: Int
    /// The size of its weight files. The list leaves it out for some models.
    public var sizeBytes: Int64?
    /// `qwen3`: what mlx-lm looks up to find the code that runs the model.
    public var modelType: String?
    /// You have to accept its terms on the website, signed in, before you can download it.
    public var isGated: Bool
    /// `2026-11-11`.
    public var updated: String?

    public init(id: String, downloads: Int = 0, sizeBytes: Int64? = nil, modelType: String? = nil, isGated: Bool = false, updated: String? = nil) {
        self.id = id
        self.downloads = downloads
        self.sizeBytes = sizeBytes
        self.modelType = modelType
        self.isGated = isGated
        self.updated = updated
    }

    /// The name without its owner.
    public var name: String { id.split(separator: "/").last.map(String.init) ?? id }
    public var url: URL? { URL(string: "https://huggingface.co/\(id)") }
}

public struct CatalogError: Error, Equatable, CustomStringConvertible, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

/// Where the picker gets its models. The app uses `HuggingFaceCatalog`; tests and the simulation bring their own.
public protocol ModelCatalog: Sendable {
    /// Language models whose name contains `query` (every one when it is empty), most downloaded first.
    func models(matching query: String) async throws -> [HubModel]
    /// The size of one model's files, for a model the list has no size for.
    func size(of repository: String) async throws -> Int64
    /// What the model says about itself, read from its `config.json`.
    func shape(of repository: String) async throws -> ModelShape?
    /// The model types mlx-lm can run, or nil when that cannot be found out.
    func supportedModels() async -> MLXSupport?
}

/// The models the `mlx-community` organization publishes on Hugging Face.
///
/// Every request is an anonymous GET: no account, no token, nothing about this Mac.
public struct HuggingFaceCatalog: ModelCatalog {
    public static let organization = "mlx-community"
    /// How many models one search asks for.
    public static let pageSize = 200

    let transport: any HTTPTransport
    let environment: SystemEnvironment

    public init(transport: any HTTPTransport = URLSessionTransport(), environment: SystemEnvironment) {
        self.transport = transport
        self.environment = environment
    }

    static func listURL(matching query: String) -> URL {
        var components = URLComponents(string: "https://huggingface.co/api/models")!
        var items = [URLQueryItem(name: "author", value: organization), URLQueryItem(name: "sort", value: "downloads"),
                     URLQueryItem(name: "direction", value: "-1"), URLQueryItem(name: "limit", value: String(pageSize))]
        if !query.isEmpty { items.append(URLQueryItem(name: "search", value: query)) }
        for field in ["downloads", "safetensors", "pipeline_tag", "library_name", "gated", "lastModified", "config"] {
            items.append(URLQueryItem(name: "expand[]", value: field))
        }
        components.queryItems = items
        return components.url!
    }

    public func models(matching query: String) async throws -> [HubModel] {
        let data = try await get(Self.listURL(matching: query.trimmingCharacters(in: .whitespacesAndNewlines)))
        return try Self.decodeList(data)
    }

    /// Keeps the models that chat: the list also has speech, transcription and image models.
    static func decodeList(_ data: Data) throws -> [HubModel] {
        struct Safetensors: Decodable { var totalFileSize: Int64? }
        struct Tokenizer: Decodable { var chat_template: Anything? }
        struct Config: Decodable {
            var model_type: String?
            var chat_template_jinja: String?
            var tokenizer_config: Tokenizer?
        }
        struct Entry: Decodable {
            var id: String
            var downloads: Int?
            var pipeline_tag: String?
            var library_name: String?
            var gated: Anything?
            var lastModified: String?
            var safetensors: Safetensors?
            var config: Config?
        }
        let entries: [Entry]
        do {
            entries = try JSONDecoder().decode([Entry].self, from: data)
        } catch {
            throw CatalogError("Hugging Face sent a list this version cannot read")
        }
        return entries.compactMap { entry in
            let hasTemplate = entry.config?.chat_template_jinja != nil || entry.config?.tokenizer_config?.chat_template != nil
            let chats: Bool
            switch entry.pipeline_tag {
            case "text-generation", "image-text-to-text": chats = true
            // Some models carry no tag. One with a chat template is for chatting.
            case nil: chats = hasTemplate
            default: chats = false
            }
            guard chats, entry.library_name != "mlx-audio", ModelRegistry.isValidRepository(entry.id) else { return nil }
            return HubModel(id: entry.id, downloads: entry.downloads ?? 0, sizeBytes: entry.safetensors?.totalFileSize,
                            modelType: entry.config?.model_type, isGated: entry.gated.map { $0 != .bool(false) } ?? false,
                            updated: entry.lastModified.map { String($0.prefix(10)) })
        }
    }

    public func size(of repository: String) async throws -> Int64 {
        struct File: Decodable { var size: Int64? }
        let data = try await get(try Self.url("https://huggingface.co/api/models/\(repository)/tree/main?recursive=true", repository))
        guard let files = try? JSONDecoder().decode([File].self, from: data) else {
            throw CatalogError("Hugging Face sent a file list this version cannot read")
        }
        return files.reduce(0) { $0 + ($1.size ?? 0) }
    }

    public func shape(of repository: String) async throws -> ModelShape? {
        ModelShape.parse(try await get(try Self.url("https://huggingface.co/\(repository)/resolve/main/config.json", repository)))
    }

    /// What the installed mlx-lm can run, or, before it is installed, what the version Homebrew would install can.
    public func supportedModels() async -> MLXSupport? {
        if let installed = MLXSupport.installed(environment: environment) { return installed }
        struct Formula: Decodable {
            struct Versions: Decodable { var stable: String }
            var versions: Versions
        }
        struct File: Decodable { var name: String }
        guard let formula = try? await get(URL(string: "https://formulae.brew.sh/api/formula/mlx-lm.json")!),
              let version = (try? JSONDecoder().decode(Formula.self, from: formula))?.versions.stable,
              version.range(of: "^[0-9A-Za-z.]+$", options: .regularExpression) != nil,
              let listURL = URL(string: "https://api.github.com/repos/ml-explore/mlx-lm/contents/mlx_lm/models?ref=v\(version)"),
              let utilitiesURL = URL(string: "https://raw.githubusercontent.com/ml-explore/mlx-lm/v\(version)/mlx_lm/utils.py"),
              let list = try? await get(listURL), let files = try? JSONDecoder().decode([File].self, from: list),
              let utilities = try? await get(utilitiesURL) else { return nil }
        return MLXSupport(fileNames: files.map(\.name), utilities: String(decoding: utilities, as: UTF8.self))
    }

    private static func url(_ text: String, _ repository: String) throws -> URL {
        guard ModelRegistry.isValidRepository(repository), let url = URL(string: text) else {
            throw CatalogError("'\(repository)' is not a Hugging Face repository")
        }
        return url
    }

    private func get(_ url: URL) async throws -> Data {
        let host = url.host ?? "the server"
        let data: Data, response: HTTPURLResponse
        do {
            (data, response) = try await transport.get(url, timeout: 20)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw CatalogError("could not reach \(host)")
        }
        switch response.statusCode {
        case 200: return data
        case 401, 403: throw CatalogError("\(host) wants you to sign in for this model")
        case 404: throw CatalogError("\(host) has no such model")
        case 429: throw CatalogError("\(host) is turning requests away for now; try again in a few minutes")
        default: throw CatalogError("\(host) answered with status \(response.statusCode)")
        }
    }
}

/// A JSON value that may be more than one type. `gated` is `false`, `"auto"` or `"manual"`.
enum Anything: Decodable, Equatable {
    case bool(Bool)
    case other

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = (try? container.decode(Bool.self)).map(Anything.bool) ?? .other
    }
}

/// The model types a version of mlx-lm can run: one file each in its `models` folder, plus the other names it maps to them.
public struct MLXSupport: Equatable, Sendable {
    public var types: Set<String>

    public init(types: Set<String>) {
        self.types = types
    }

    /// `utilities` is the text of mlx-lm's `utils.py`, which holds `MODEL_REMAPPING`.
    public init(fileNames: [String], utilities: String) {
        types = Set(fileNames.filter { $0.hasSuffix(".py") && !$0.hasPrefix("_") }.map { String($0.dropLast(3)) })
        guard let start = utilities.range(of: "MODEL_REMAPPING = {"),
              let end = utilities.range(of: "\n}", range: start.upperBound..<utilities.endIndex) else { return }
        let table = String(utilities[start.upperBound..<end.lowerBound])
        for match in table.matches(of: #/"([^"]+)":\s*"([^"]+)"/#) where types.contains(String(match.2)) {
            types.insert(String(match.1))
        }
    }

    /// A model that does not say its type gets the benefit of the doubt.
    public func supports(_ modelType: String?) -> Bool {
        modelType.map(types.contains) ?? true
    }

    public static func installed(environment: SystemEnvironment) -> MLXSupport? {
        let fileManager = FileManager.default
        let library = environment.brewPrefix.appendingPathComponent("opt/mlx-lm/libexec/lib")
        for python in ((try? fileManager.contentsOfDirectory(atPath: library.path)) ?? []).sorted().reversed() where python.hasPrefix("python") {
            let package = library.appendingPathComponent("\(python)/site-packages/mlx_lm")
            guard let names = try? fileManager.contentsOfDirectory(atPath: package.appendingPathComponent("models").path), !names.isEmpty else { continue }
            let utilities = (try? String(contentsOf: package.appendingPathComponent("utils.py"), encoding: .utf8)) ?? ""
            return MLXSupport(fileNames: names, utilities: utilities)
        }
        return nil
    }
}
