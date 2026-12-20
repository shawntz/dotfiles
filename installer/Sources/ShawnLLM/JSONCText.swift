import Foundation

/// A JSON value, as `shawn llm use` reads and writes agent settings.
public indirect enum JSONCValue: Sendable, CustomStringConvertible {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONCValue])
    case object([Member])

    public struct Member: Sendable, Equatable {
        public var key: String
        public var value: JSONCValue

        public init(_ key: String, _ value: JSONCValue) {
            self.key = key
            self.value = value
        }
    }

    /// The value of `key` in an object. A key written twice means its last value, as in JavaScript.
    public subscript(key: String) -> JSONCValue? {
        guard case .object(let members) = self else { return nil }
        return members.last(where: { $0.key == key })?.value
    }

    public var string: String? {
        if case .string(let text) = self { return text }
        return nil
    }

    public var int: Int? {
        if case .number(let number) = self, number == number.rounded(), abs(number) < 1e15 { return Int(number) }
        return nil
    }

    public var members: [Member]? {
        if case .object(let members) = self { return members }
        return nil
    }

    public var description: String { JSONCText.render(self, indent: "", unit: "  ") }
}

extension JSONCValue: Equatable {
    /// Objects are equal when they have the same keys with equal values, in any order.
    public static func == (lhs: JSONCValue, rhs: JSONCValue) -> Bool {
        switch (lhs, rhs) {
        case (.null, .null): return true
        case (.bool(let left), .bool(let right)): return left == right
        case (.number(let left), .number(let right)): return left == right
        case (.string(let left), .string(let right)): return left.unicodeScalars.elementsEqual(right.unicodeScalars)
        case (.array(let left), .array(let right)): return left == right
        case (.object(let left), .object(let right)):
            let keys = Set(left.map(\.key))
            guard keys == Set(right.map(\.key)) else { return false }
            return keys.allSatisfy { lhs[$0] == rhs[$0] }
        default: return false
        }
    }
}

extension JSONCValue: ExpressibleByStringLiteral, ExpressibleByIntegerLiteral, ExpressibleByBooleanLiteral,
                      ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(integerLiteral value: Int) { self = .number(Double(value)) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(arrayLiteral elements: JSONCValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, JSONCValue)...) { self = .object(elements.map { Member($0.0, $0.1) }) }
}

/// What is wrong with a settings file, with the line it is on.
public struct JSONCError: Error, Equatable, CustomStringConvertible {
    public let line: Int
    public let message: String

    public var description: String { "line \(line): \(message)" }
}

/// The text of a JSON settings file, comments and trailing commas allowed, edited in place.
///
/// An edit replaces or inserts only the text of the key it changes. Comments, spacing, key order and every other key
/// stay exactly as they were, so a diff shows only what changed. Setting a key to the value it already has leaves the
/// text alone.
public struct JSONCText: Sendable, Equatable {
    public let text: String
    private let root: Node?

    /// Throws when the text is not JSON. Empty text, or only whitespace and comments, is a file with nothing in it yet.
    public init(_ text: String) throws {
        self.text = text
        var parser = Parser(bytes: Array(text.utf8))
        root = try parser.parseDocument()
    }

    public static func == (lhs: JSONCText, rhs: JSONCText) -> Bool { lhs.text == rhs.text }

    /// The whole document, or nil when it is empty.
    public var value: JSONCValue? { root?.value }

    public func value(at path: [String]) -> JSONCValue? {
        var current = value
        for key in path { current = current?[key] }
        return current
    }

    /// The document with `path` set to `value`, creating the objects on the way. Throws when the document is not an object.
    public func setting(_ path: [String], to value: JSONCValue) throws -> JSONCText {
        precondition(!path.isEmpty, "a path names at least one key")
        let bytes = Array(text.utf8)
        let unit = indentUnit(bytes)
        guard let root else {
            let rendered = Self.render(Self.nest(path[...], value), indent: "", unit: unit) + "\n"
            let lead = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "" : text + (text.hasSuffix("\n") ? "" : "\n")
            return try JSONCText(lead + rendered)
        }
        guard case .object = root.kind else { throw JSONCError(line: 1, message: "the file holds \(root.kindName), not an object of settings") }
        var node = root
        for (depth, key) in path.enumerated() {
            guard case .object(let entries) = node.kind else { break }
            let rest = path[(depth + 1)...]
            guard let entry = entries.last(where: { $0.key == key }) else {
                return try insert(key, Self.nest(rest, value), into: node, bytes: bytes, unit: unit)
            }
            if rest.isEmpty {
                if entry.value.value == value { return self }
                return try replace(entry.value, with: value, indent: lineIndent(bytes, at: entry.keyStart), bytes: bytes, unit: unit)
            }
            guard case .object = entry.value.kind else {
                return try replace(entry.value, with: Self.nest(rest, value), indent: lineIndent(bytes, at: entry.keyStart), bytes: bytes, unit: unit)
            }
            node = entry.value
        }
        return self
    }

    /// The document without `path`. Missing keys change nothing.
    public func removing(_ path: [String]) throws -> JSONCText {
        guard let last = path.last, var node = root else { return self }
        for key in path.dropLast() {
            guard case .object(let entries) = node.kind, let entry = entries.last(where: { $0.key == key }) else { return self }
            node = entry.value
        }
        guard case .object(let entries) = node.kind, let index = entries.lastIndex(where: { $0.key == last }) else { return self }
        let bytes = Array(text.utf8)
        let entry = entries[index]
        if entries.count == 1 {
            return try edited(bytes, [(node.start..<node.end, "{}")])
        }
        if index < entries.count - 1, let comma = commaAfter(bytes, entry.value.end) {
            // The member, its comma and a comment on the same line. Comments on the lines below belong to the next member.
            let ownLine = ownsLine(bytes, at: entry.keyStart)
            let start = ownLine ? lineStart(bytes, at: entry.keyStart) : entry.keyStart
            var end = endOfLine(bytes, after: comma + 1)
            if ownLine, end < bytes.count, bytes[end] == UInt8(ascii: "\n") { end += 1 }
            return try edited(bytes, [(start..<end, "")])
        }
        // The last member: take its own comma along when it has one, otherwise the comma before it.
        let previous = entries[index - 1]
        var start = entry.keyStart
        if ownsLine(bytes, at: entry.keyStart) { start = lineStart(bytes, at: entry.keyStart) - 1 }
        var edits: [(Range<Int>, String)] = []
        if let comma = commaAfter(bytes, entry.value.end) {
            edits.append((start..<(comma + 1), ""))
        } else {
            edits.append((start..<entry.value.end, ""))
            if let comma = commaAfter(bytes, previous.value.end) { edits.append((comma..<(comma + 1), "")) }
        }
        return try edited(bytes, edits)
    }

    // MARK: Edits

    private static func nest(_ path: ArraySlice<String>, _ value: JSONCValue) -> JSONCValue {
        guard let first = path.first else { return value }
        return .object([JSONCValue.Member(first, nest(path.dropFirst(), value))])
    }

    private func replace(_ node: Node, with value: JSONCValue, indent: String, bytes: [UInt8], unit: String) throws -> JSONCText {
        try edited(bytes, [(node.start..<node.end, Self.render(value, indent: indent, unit: unit))])
    }

    private func insert(_ key: String, _ value: JSONCValue, into object: Node, bytes: [UInt8], unit: String) throws -> JSONCText {
        guard case .object(let entries) = object.kind else { return self }
        let objectIndent = lineIndent(bytes, at: object.start)
        guard let last = entries.last else {
            let member = objectIndent + unit + Self.member(key, value, indent: objectIndent + unit, unit: unit)
            let inside = bytes[(object.start + 1)..<(object.end - 1)]
            if inside.allSatisfy(Parser.isWhitespace) {
                return try edited(bytes, [(object.start..<object.end, "{\n" + member + "\n" + objectIndent + "}")])
            }
            return try edited(bytes, [((object.start + 1)..<(object.start + 1), "\n" + member)])
        }
        // Members written on one line with the brace: write the object out again, one member per line.
        if !bytes[object.start..<last.keyStart].contains(UInt8(ascii: "\n")) {
            guard case .object(var members) = object.value else { return self }
            members.append(JSONCValue.Member(key, value))
            return try edited(bytes, [(object.start..<object.end, Self.render(.object(members), indent: objectIndent, unit: unit))])
        }
        let indent = lineIndent(bytes, at: last.keyStart)
        let member = indent + Self.member(key, value, indent: indent, unit: unit)
        if let comma = commaAfter(bytes, last.value.end) {
            // Trailing commas are this file's style, so the new member gets one too.
            let at = endOfLine(bytes, after: comma + 1)
            return try edited(bytes, [(at..<at, "\n" + member + ",")])
        }
        let at = endOfLine(bytes, after: last.value.end)
        if at == last.value.end { return try edited(bytes, [(at..<at, ",\n" + member)]) }
        return try edited(bytes, [(at..<at, "\n" + member), (last.value.end..<last.value.end, ",")])
    }

    /// Applies non-overlapping edits, last first so earlier offsets stay right.
    private func edited(_ bytes: [UInt8], _ edits: [(Range<Int>, String)]) throws -> JSONCText {
        var result = bytes
        for (range, replacement) in edits.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            result.replaceSubrange(range, with: Array(replacement.utf8))
        }
        return try JSONCText(String(decoding: result, as: UTF8.self))
    }

    // MARK: Layout

    private func lineStart(_ bytes: [UInt8], at offset: Int) -> Int {
        var index = offset
        while index > 0, bytes[index - 1] != UInt8(ascii: "\n") { index -= 1 }
        return index
    }

    /// The spaces and tabs that start the line `offset` is on.
    private func lineIndent(_ bytes: [UInt8], at offset: Int) -> String {
        var index = lineStart(bytes, at: offset)
        var indent = ""
        while index < bytes.count, bytes[index] == UInt8(ascii: " ") || bytes[index] == UInt8(ascii: "\t") {
            indent.append(Character(UnicodeScalar(bytes[index])))
            index += 1
        }
        return indent
    }

    /// True when only spaces and tabs come before `offset` on its line.
    private func ownsLine(_ bytes: [UInt8], at offset: Int) -> Bool {
        let start = lineStart(bytes, at: offset)
        return start > 0 && bytes[start..<offset].allSatisfy { $0 == UInt8(ascii: " ") || $0 == UInt8(ascii: "\t") }
    }

    /// Where to put a new line after `offset`: past a comment that ends this line, or `offset` itself.
    private func endOfLine(_ bytes: [UInt8], after offset: Int) -> Int {
        var index = offset
        while index < bytes.count, bytes[index] == UInt8(ascii: " ") || bytes[index] == UInt8(ascii: "\t") { index += 1 }
        guard index + 1 < bytes.count, bytes[index] == UInt8(ascii: "/"), bytes[index + 1] == UInt8(ascii: "/") else { return offset }
        while index < bytes.count, bytes[index] != UInt8(ascii: "\n") { index += 1 }
        return index
    }

    /// The comma right after a value, past spaces and comments.
    private func commaAfter(_ bytes: [UInt8], _ offset: Int) -> Int? {
        var parser = Parser(bytes: bytes, position: offset)
        parser.skipTrivia()
        return parser.peek == UInt8(ascii: ",") ? parser.position : nil
    }

    /// The file's indentation step, from its first indented key. Two spaces for a new file.
    private func indentUnit(_ bytes: [UInt8]) -> String {
        guard let root, case .object(let entries) = root.kind, let first = entries.first else { return "  " }
        let indent = lineIndent(bytes, at: first.keyStart)
        let outer = lineIndent(bytes, at: root.start)
        guard ownsLine(bytes, at: first.keyStart), indent.count > outer.count, indent.hasPrefix(outer) else { return "  " }
        return String(indent.dropFirst(outer.count))
    }

    // MARK: Writing values

    private static func member(_ key: String, _ value: JSONCValue, indent: String, unit: String) -> String {
        quoted(key) + ": " + render(value, indent: indent, unit: unit)
    }

    /// `value` as JSON whose first line continues a line indented by `indent`.
    static func render(_ value: JSONCValue, indent: String, unit: String) -> String {
        switch value {
        case .null: return "null"
        case .bool(let flag): return flag ? "true" : "false"
        case .number(let number):
            if number == number.rounded(), abs(number) < 1e15 { return String(Int64(number)) }
            return String(number)
        case .string(let text): return quoted(text)
        case .array(let items):
            guard !items.isEmpty else { return "[]" }
            if items.allSatisfy(\.isScalar) { return "[" + items.map { render($0, indent: indent, unit: unit) }.joined(separator: ", ") + "]" }
            let inner = indent + unit
            return "[\n" + items.map { inner + render($0, indent: inner, unit: unit) }.joined(separator: ",\n") + "\n" + indent + "]"
        case .object(let members):
            guard !members.isEmpty else { return "{}" }
            let inner = indent + unit
            return "{\n" + members.map { inner + member($0.key, $0.value, indent: inner, unit: unit) }.joined(separator: ",\n") + "\n" + indent + "}"
        }
    }

    static func quoted(_ text: String) -> String {
        var result = "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case _ where scalar.value < 0x20: result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result + "\""
    }
}

private extension JSONCValue {
    var isScalar: Bool {
        switch self {
        case .array, .object: return false
        default: return true
        }
    }
}

// MARK: Reading

/// A parsed value and the bytes it came from.
private final class Node: Sendable {
    struct Entry: Sendable {
        let key: String
        /// Where the key's opening quote is.
        let keyStart: Int
        let value: Node
    }

    enum Kind: Sendable {
        case object([Entry])
        case array([Node])
        case scalar(JSONCValue)
    }

    let start: Int
    let end: Int
    let kind: Kind

    init(start: Int, end: Int, kind: Kind) {
        self.start = start
        self.end = end
        self.kind = kind
    }

    var value: JSONCValue {
        switch kind {
        case .object(let entries): return .object(entries.map { JSONCValue.Member($0.key, $0.value.value) })
        case .array(let items): return .array(items.map(\.value))
        case .scalar(let value): return value
        }
    }

    var kindName: String {
        switch kind {
        case .object: return "an object"
        case .array: return "a list"
        case .scalar: return "a single value"
        }
    }
}

private struct Parser {
    let bytes: [UInt8]
    var position = 0

    init(bytes: [UInt8], position: Int = 0) {
        self.bytes = bytes
        self.position = position
    }

    var peek: UInt8? { position < bytes.count ? bytes[position] : nil }

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x0A || byte == 0x0D || byte == 0x09
    }

    mutating func parseDocument() throws -> Node? {
        if bytes.starts(with: [0xEF, 0xBB, 0xBF]) { position = 3 }
        skipTrivia()
        guard peek != nil else { return nil }
        let node = try parseValue(depth: 0)
        skipTrivia()
        if peek != nil { throw error("there is more after the end of the settings") }
        return node
    }

    mutating func skipTrivia() {
        while let byte = peek {
            if Self.isWhitespace(byte) {
                position += 1
            } else if byte == UInt8(ascii: "/"), position + 1 < bytes.count, bytes[position + 1] == UInt8(ascii: "/") {
                while let next = peek, next != UInt8(ascii: "\n") { position += 1 }
            } else if byte == UInt8(ascii: "/"), position + 1 < bytes.count, bytes[position + 1] == UInt8(ascii: "*") {
                position += 2
                while position + 1 < bytes.count, !(bytes[position] == UInt8(ascii: "*") && bytes[position + 1] == UInt8(ascii: "/")) { position += 1 }
                position = min(bytes.count, position + 2)
            } else {
                return
            }
        }
    }

    private mutating func parseValue(depth: Int) throws -> Node {
        guard depth < 200 else { throw error("the settings nest too deeply") }
        let start = position
        switch peek {
        case UInt8(ascii: "{"): return try parseObject(depth: depth)
        case UInt8(ascii: "["): return try parseArray(depth: depth)
        case UInt8(ascii: "\""):
            let text = try parseString()
            return Node(start: start, end: position, kind: .scalar(.string(text)))
        case UInt8(ascii: "t"): try expect("true"); return Node(start: start, end: position, kind: .scalar(.bool(true)))
        case UInt8(ascii: "f"): try expect("false"); return Node(start: start, end: position, kind: .scalar(.bool(false)))
        case UInt8(ascii: "n"): try expect("null"); return Node(start: start, end: position, kind: .scalar(.null))
        case let byte? where byte == UInt8(ascii: "-") || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte):
            while let next = peek, "+-.eE0123456789".utf8.contains(next) { position += 1 }
            guard let number = Double(String(decoding: bytes[start..<position], as: UTF8.self)) else { throw error("this number is not valid", at: start) }
            return Node(start: start, end: position, kind: .scalar(.number(number)))
        case nil: throw error("the file ends where a value should be")
        default: throw error("expected a value here")
        }
    }

    private mutating func parseObject(depth: Int) throws -> Node {
        let start = position
        position += 1
        var entries: [Node.Entry] = []
        skipTrivia()
        while peek != UInt8(ascii: "}") {
            guard peek == UInt8(ascii: "\"") else { throw error(peek == nil ? "the file ends inside an object" : "expected a key in double quotes") }
            let keyStart = position
            let key = try parseString()
            skipTrivia()
            guard peek == UInt8(ascii: ":") else { throw error("expected a colon after \"\(key)\"") }
            position += 1
            skipTrivia()
            entries.append(Node.Entry(key: key, keyStart: keyStart, value: try parseValue(depth: depth + 1)))
            skipTrivia()
            if peek == UInt8(ascii: ",") {
                position += 1
                skipTrivia()
            } else if peek != UInt8(ascii: "}") {
                throw error(peek == nil ? "the file ends inside an object" : "expected a comma or a closing brace")
            }
        }
        position += 1
        return Node(start: start, end: position, kind: .object(entries))
    }

    private mutating func parseArray(depth: Int) throws -> Node {
        let start = position
        position += 1
        var items: [Node] = []
        skipTrivia()
        while peek != UInt8(ascii: "]") {
            guard peek != nil else { throw error("the file ends inside a list") }
            items.append(try parseValue(depth: depth + 1))
            skipTrivia()
            if peek == UInt8(ascii: ",") {
                position += 1
                skipTrivia()
            } else if peek != UInt8(ascii: "]") {
                throw error(peek == nil ? "the file ends inside a list" : "expected a comma or a closing bracket")
            }
        }
        position += 1
        return Node(start: start, end: position, kind: .array(items))
    }

    private mutating func parseString() throws -> String {
        let start = position
        position += 1
        var buffer: [UInt8] = []
        while true {
            guard let byte = peek else { throw error("this text has no closing quote", at: start) }
            position += 1
            switch byte {
            case UInt8(ascii: "\""):
                return String(decoding: buffer, as: UTF8.self)
            case UInt8(ascii: "\\"):
                guard let escaped = peek else { throw error("this text has no closing quote", at: start) }
                position += 1
                switch escaped {
                case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): buffer.append(escaped)
                case UInt8(ascii: "b"): buffer.append(0x08)
                case UInt8(ascii: "f"): buffer.append(0x0C)
                case UInt8(ascii: "n"): buffer.append(0x0A)
                case UInt8(ascii: "r"): buffer.append(0x0D)
                case UInt8(ascii: "t"): buffer.append(0x09)
                case UInt8(ascii: "u"):
                    var scalar = try hex4()
                    if (0xD800..<0xDC00).contains(scalar), peek == UInt8(ascii: "\\"), position + 1 < bytes.count, bytes[position + 1] == UInt8(ascii: "u") {
                        position += 2
                        let low = try hex4()
                        scalar = 0x10000 + ((scalar - 0xD800) << 10) + (low - 0xDC00)
                    }
                    buffer.append(contentsOf: Array(String(UnicodeScalar(scalar).map(Character.init) ?? "\u{FFFD}").utf8))
                default: throw error("\\\(Character(UnicodeScalar(escaped))) is not an escape JSON knows")
                }
            default:
                buffer.append(byte)
            }
        }
    }

    private mutating func hex4() throws -> UInt32 {
        guard position + 4 <= bytes.count, let value = UInt32(String(decoding: bytes[position..<(position + 4)], as: UTF8.self), radix: 16) else {
            throw error("\\u needs four hex digits")
        }
        position += 4
        return value
    }

    private mutating func expect(_ word: String) throws {
        let expected = Array(word.utf8)
        guard bytes[position...].starts(with: expected) else { throw error("expected a value here") }
        position += expected.count
    }

    private func error(_ message: String, at offset: Int? = nil) -> JSONCError {
        let end = min(offset ?? position, bytes.count)
        return JSONCError(line: bytes[..<end].filter { $0 == UInt8(ascii: "\n") }.count + 1, message: message)
    }
}
