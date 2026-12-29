import Foundation

// MARK: - Model

/// A GitHub-flavoured markdown table, read out of an `.unknown` block for the
/// reading surface.
///
/// The parser never sees a table as its own kind: `parseEditorBlocks` groups
/// it, like any other construct it can't model, into one verbatim `.unknown`
/// block, so a save writes the source back byte for byte. This is a **display**
/// interpretation of that text only — nothing here is written back, and the
/// editing surface still shows (and edits) the markdown source.
public struct MarkdownTable: Equatable {
    public enum Alignment: Equatable {
        /// No colon in the delimiter: drawn leading. Not `none`, which an
        /// `Alignment?` would read as `nil`.
        case unspecified, leading, center, trailing
    }

    /// Header cells, as inline markdown with `\|` already unescaped.
    public let header: [String]
    public let alignments: [Alignment]
    /// Body rows, each padded or truncated to the header's column count — what
    /// GFM does with a ragged row.
    public let rows: [[String]]

    public var columnCount: Int { header.count }
}

/// Reads `text` as a GFM table, or returns `nil` when it is anything else.
///
/// Deliberately strict, because a `nil` keeps today's verbatim panel and a
/// false positive would redraw content as something it isn't: the first line
/// is the header row, the second a delimiter row (`---`, `:--`, `--:`, `:-:`
/// cells) with the same number of cells, and **every** following line is a
/// row containing an unescaped `|`. Leading prose, a trailing paragraph line
/// or an indented line (four spaces is code in CommonMark) all decline.
public func parseMarkdownTable(_ text: String) -> MarkdownTable? {
    parseMarkdownTable(rows: text.components(separatedBy: "\n"))
}

/// The same over lines already split into rows, for a caller that joins a row
/// whose cell holds a line break.
func parseMarkdownTable(rows lines: [String]) -> MarkdownTable? {
    guard lines.count >= 2, lines.allSatisfy({ !$0.hasPrefix("    ") && !$0.hasPrefix("\t") }) else { return nil }

    guard let header = tableRowCells(lines[0]), let delimiter = tableRowCells(lines[1]),
        header.count == delimiter.count
    else { return nil }
    var alignments: [MarkdownTable.Alignment] = []
    for cell in delimiter {
        guard let alignment = delimiterAlignment(cell) else { return nil }
        alignments.append(alignment)
    }

    var rows: [[String]] = []
    for line in lines.dropFirst(2) {
        guard var cells = tableRowCells(line) else { return nil }
        if cells.count > header.count {
            cells.removeLast(cells.count - header.count)
        } else if cells.count < header.count {
            cells.append(contentsOf: Array(repeating: "", count: header.count - cells.count))
        }
        rows.append(cells)
    }
    return MarkdownTable(header: header, alignments: alignments, rows: rows)
}

/// Splits one table line into trimmed cells on unescaped pipes, dropping the
/// optional leading and trailing pipe. `nil` when the line has no unescaped
/// pipe at all — it is not a table row. `\|` is a literal pipe inside a cell
/// (GFM requires the escape even inside a code span) and is unescaped here;
/// every other backslash escape is left for the inline markdown renderer.
func markdownTableRowCells(_ line: String) -> [String]? {
    tableRowCells(line)
}

private func tableRowCells(_ line: String) -> [String]? {
    var cells: [String] = []
    var current = ""
    var sawPipe = false
    var escaped = false
    // Whether the last non-blank character was an unescaped `|` — an outer pipe.
    var endedOnPipe = false
    for character in line {
        if character != " ", character != "\t" { endedOnPipe = !escaped && character == "|" }
        if escaped {
            if character != "|" { current.append("\\") }
            current.append(character)
            escaped = false
        } else if character == "\\" {
            escaped = true
        } else if character == "|" {
            sawPipe = true
            cells.append(current)
            current = ""
        } else {
            current.append(character)
        }
    }
    if escaped { current.append("\\") }
    cells.append(current)
    guard sawPipe else { return nil }

    // A leading `|` leaves an empty first piece and a trailing one an empty
    // last; only those are dropped, so an empty first or last *cell* survives.
    let trimmed = line.trimmingCharacters(in: .whitespaces)
    if trimmed.hasPrefix("|") { cells.removeFirst() }
    if endedOnPipe, !cells.isEmpty { cells.removeLast() }
    guard !cells.isEmpty else { return nil }
    return cells.map { $0.trimmingCharacters(in: .whitespaces) }
}

/// The alignment a delimiter cell declares, or `nil` when it isn't one.
private func delimiterAlignment(_ cell: String) -> MarkdownTable.Alignment? {
    let leadingColon = cell.hasPrefix(":")
    let trailingColon = cell.count > 1 && cell.hasSuffix(":")
    let dashes = cell.dropFirst(leadingColon ? 1 : 0).dropLast(trailingColon ? 1 : 0)
    guard !dashes.isEmpty, dashes.allSatisfy({ $0 == "-" }) else { return nil }
    switch (leadingColon, trailingColon) {
    case (true, true): return .center
    case (true, false): return .leading
    case (false, true): return .trailing
    case (false, false): return .unspecified
    }
}
