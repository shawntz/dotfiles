import Foundation

/// A unified diff of two texts, as `diff -u` prints it, for showing what a dry run would change.
public enum LineDiff {
    public enum Line: Equatable, Sendable {
        case hunk(String)
        case same(String)
        case removed(String)
        case added(String)
    }

    /// Hunks with `context` unchanged lines around each change. Empty when the texts are the same.
    public static func unified(from old: String, to new: String, context: Int = 3) -> [Line] {
        let before = lines(old)
        let after = lines(new)
        let script = edits(before, after)
        guard script.contains(where: { $0.kind != .same }) else { return [] }

        // Group the edit script into hunks that share context.
        var hunks: [Range<Int>] = []
        for (index, edit) in script.enumerated() where edit.kind != .same {
            let start = max(0, index - context)
            let end = min(script.count, index + context + 1)
            if let last = hunks.last, start <= last.upperBound {
                hunks[hunks.count - 1] = last.lowerBound..<max(last.upperBound, end)
            } else {
                hunks.append(start..<end)
            }
        }
        var output: [Line] = []
        for hunk in hunks {
            let slice = script[hunk]
            let oldStart = slice.first.map { $0.oldIndex } ?? 0
            let newStart = slice.first.map { $0.newIndex } ?? 0
            let oldCount = slice.filter { $0.kind != .added }.count
            let newCount = slice.filter { $0.kind != .removed }.count
            output.append(.hunk("@@ -\(range(oldStart, oldCount)) +\(range(newStart, newCount)) @@"))
            for edit in slice {
                switch edit.kind {
                case .same: output.append(.same(before[edit.oldIndex]))
                case .removed: output.append(.removed(before[edit.oldIndex]))
                case .added: output.append(.added(after[edit.newIndex]))
                }
            }
        }
        return output
    }

    /// `diff -u` numbering: an empty range is shown at the line before it.
    private static func range(_ start: Int, _ count: Int) -> String {
        count == 0 ? "\(start),0" : count == 1 ? "\(start + 1)" : "\(start + 1),\(count)"
    }

    private static func lines(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        var result = text.components(separatedBy: "\n")
        if text.hasSuffix("\n") { result.removeLast() }
        return result
    }

    private enum Kind { case same, removed, added }

    private struct Edit {
        let kind: Kind
        /// For `.added`, where the old text is at this point.
        let oldIndex: Int
        /// For `.removed`, where the new text is at this point.
        let newIndex: Int
    }

    /// A shortest edit script from a longest common subsequence. Settings files are small, so the table is too.
    private static func edits(_ old: [String], _ new: [String]) -> [Edit] {
        let rows = old.count + 1
        let columns = new.count + 1
        var table = [Int](repeating: 0, count: rows * columns)
        for i in stride(from: old.count - 1, through: 0, by: -1) {
            for j in stride(from: new.count - 1, through: 0, by: -1) {
                table[i * columns + j] = old[i] == new[j]
                    ? table[(i + 1) * columns + j + 1] + 1
                    : max(table[(i + 1) * columns + j], table[i * columns + j + 1])
            }
        }
        var result: [Edit] = []
        var i = 0
        var j = 0
        while i < old.count || j < new.count {
            if i < old.count, j < new.count, old[i] == new[j] {
                result.append(Edit(kind: .same, oldIndex: i, newIndex: j))
                i += 1
                j += 1
            } else if i < old.count, j == new.count || table[(i + 1) * columns + j] >= table[i * columns + j + 1] {
                // Removed lines before added ones, as diff prints a change.
                result.append(Edit(kind: .removed, oldIndex: i, newIndex: j))
                i += 1
            } else {
                result.append(Edit(kind: .added, oldIndex: i, newIndex: j))
                j += 1
            }
        }
        return result
    }
}
