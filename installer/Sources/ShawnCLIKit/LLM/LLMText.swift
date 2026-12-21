import Foundation

/// Columns of text, padded to their widest cell.
struct TextTable {
    var header: [String]
    var rows: [[String]] = []

    /// `paint` colors a cell after it is padded: row (nil for the header), column, text.
    func lines(gap: Int = 3, paint: (Int?, Int, String) -> String = { _, _, text in text }) -> [String] {
        let widths = header.indices.map { column in
            ([header] + rows).map { column < $0.count ? TextWidth.of($0[column]) : 0 }.max() ?? 0
        }
        func line(_ cells: [String], row: Int?) -> String {
            let padded = cells.enumerated().map { column, cell in
                // The last column stays as it is, so no line ends in spaces.
                paint(row, column, column == cells.count - 1 ? cell : TextWidth.pad(cell, to: widths[column]))
            }
            return padded.joined(separator: String(repeating: " ", count: gap))
        }
        return [line(header, row: nil)] + rows.enumerated().map { line($1, row: $0) }
    }
}

enum LLMText {
    /// `131,072`.
    static func tokens(_ count: Int) -> String {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .decimal
        formatter.usesGroupingSeparator = true
        formatter.groupingSeparator = ","
        formatter.groupingSize = 3
        return formatter.string(from: NSNumber(value: count)) ?? String(count)
    }

    /// `12s`, `5m`, `3h 20m`, `2d 4h`.
    static func duration(_ interval: TimeInterval) -> String {
        let seconds = max(0, Int(interval))
        if seconds < 60 { return "\(seconds)s" }
        if seconds < 3600 { return "\(seconds / 60)m" }
        if seconds < 86_400 { return "\(seconds / 3600)h \(seconds % 3600 / 60)m" }
        return "\(seconds / 86_400)d \(seconds % 86_400 / 3600)h"
    }

    static let dryRun = "[dry-run]"

    /// "1 Mac", "3 Macs".
    static func count(_ number: Int, _ noun: String) -> String {
        "\(number) \(noun)\(number == 1 ? "" : "s")"
    }
}
