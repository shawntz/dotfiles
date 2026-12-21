import Foundation
import ShawnCore

/// Adds a model to `~/.config/shawn/llm.yaml` by editing its text, so comments and spacing stay as they are.
public enum LocalModelsFile {
    public struct EditError: Error, Equatable, CustomStringConvertible {
        public let message: String
        public var description: String { message }
    }

    static let header = """
    # Local models for this Mac only. 'shawn llm' reads it after llm/models.yaml in the dotfiles, and git never sees it.
    # An entry here can also change a model from that file, for example a smaller context on a Mac with less memory:
    #   models:
    #     some-alias:
    #       context: 32768

    """

    /// `text` (nil or empty for a file that does not exist yet) with one more entry under `models:`.
    ///
    /// The result is read back before it is returned. When it does not say exactly what the old text said plus the
    /// new entry, this throws, and the caller leaves the file alone.
    public static func adding(alias: String, repository: String, to text: String?) throws -> String {
        guard ModelRegistry.isValidAlias(alias), ModelRegistry.isValidRepository(repository) else {
            throw EditError(message: "'\(alias)' (\(repository)) is not something the models file can hold")
        }
        let old = text ?? ""
        let isEmpty = old.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let before: YAMLValue?
        do {
            before = try YAML.parse(old, file: "llm.yaml")
        } catch {
            throw EditError(message: "the file is not valid YAML: \(error)")
        }
        if let before, !before.isNull, before.map == nil { throw EditError(message: "the file is not a mapping") }

        var lines = isEmpty ? header.components(separatedBy: "\n").dropLast() + [""] : old.components(separatedBy: "\n")
        while lines.last == "" { lines.removeLast() }

        func entry(_ indent: String) -> [String] { ["\(indent)\(alias):", "\(indent)\(indent)hf: \(repository)"] }

        if let start = lines.firstIndex(where: { isModelsKey($0) }) {
            // `models:` with nothing after it but, at most, a comment. A flow mapping (`models: {}`) is left to the check below.
            let body = lines[(start + 1)...].enumerated().prefix { _, line in
                line.trimmingCharacters(in: .whitespaces).isEmpty || line.hasPrefix(" ") || line.hasPrefix("#")
            }.map { $0 }
            let content = body.filter { _, line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                return !trimmed.isEmpty && !trimmed.hasPrefix("#")
            }
            let indent = content.first.map { _, line in String(line.prefix { $0 == " " }) } ?? "  "
            let end = content.last.map { offset, _ in start + 1 + offset + 1 } ?? start + 1
            lines.insert(contentsOf: entry(indent), at: end)
        } else {
            if let last = lines.last, !last.isEmpty { lines.append("") }
            lines.append("models:")
            lines += entry("  ")
        }
        let result = lines.joined(separator: "\n") + "\n"

        var expected = before?.map ?? YAMLMap()
        var models = expected["models"]?.map ?? YAMLMap()
        guard !models.contains(alias) else { throw EditError(message: "it already has a model called '\(alias)'") }
        models[alias] = .map(YAMLMap([("hf", .string(repository))]))
        expected["models"] = .map(models)
        guard let after = (try? YAML.parse(result, file: "llm.yaml"))??.map, after == expected else {
            throw EditError(message: "'models:' is written in a way this cannot add to. Add the model by hand: \(alias): {hf: \(repository)}")
        }
        return result
    }

    private static func isModelsKey(_ line: String) -> Bool {
        line.range(of: "^models:[ ]*(#.*)?$", options: .regularExpression) != nil
    }
}
