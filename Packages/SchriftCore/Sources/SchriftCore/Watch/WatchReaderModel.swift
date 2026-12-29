import Foundation

/// The localized words a reader line needs that are not document content: the
/// fallback names for an image or attachment with no alt/name, the two
/// checklist states VoiceOver announces, the pending-tick marker and the
/// read-only hint for checklists that cannot be ticked on the watch.
public struct WatchReaderLabels: Sendable {
    public let image: String
    public let attachment: String
    public let checked: String
    public let unchecked: String
    public let pending: String
    public let readOnly: String

    public init(
        image: String, attachment: String, checked: String, unchecked: String,
        pending: String, readOnly: String
    ) {
        self.image = image
        self.attachment = attachment
        self.checked = checked
        self.unchecked = unchecked
        self.pending = pending
        self.readOnly = readOnly
    }
}

/// Visual and VoiceOver state for one checklist row in the watch reader.
public struct WatchChecklistPresentation: Equatable, Sendable {
    public enum CheckboxStyle: Equatable, Sendable {
        /// Tickable checked box: accent colour (`WatchPalette.glyph`).
        case interactiveChecked
        /// Tickable unchecked box: secondary ink (`WatchPalette.age`).
        case interactiveUnchecked
        /// Read-only checked box: quieter ink (`WatchPalette.age`, no accent).
        case readOnlyChecked
        /// Read-only unchecked box: dimmer quieter ink, distinct from both a
        /// tickable unchecked box and a read-only checked box.
        case readOnlyUnchecked
    }

    public let checkboxStyle: CheckboxStyle
    public let accessibilityLabel: String
}

/// Decides how one checklist row looks and speaks to VoiceOver on the watch.
public func watchChecklistPresentation(
    text: String,
    checked: Bool,
    canTick: Bool,
    isPending: Bool,
    labels: WatchReaderLabels
) -> WatchChecklistPresentation {
    let state = checked ? labels.checked : labels.unchecked
    let suffix = !canTick ? ", \(labels.readOnly)" : isPending ? ", \(labels.pending)" : ""
    let label = "\(text), \(state)\(suffix)"
    let checkboxStyle: WatchChecklistPresentation.CheckboxStyle =
        switch (canTick, checked) {
        case (true, true): .interactiveChecked
        case (true, false): .interactiveUnchecked
        case (false, true): .readOnlyChecked
        case (false, false): .readOnlyUnchecked
        }
    return WatchChecklistPresentation(
        checkboxStyle: checkboxStyle,
        accessibilityLabel: label)
}

/// One line the watch reader draws, derived from an `EditorBlock`. The view only
/// picks fonts, colours and glyphs from `kind`; everything that decides *what*
/// the line says — the bullet, the number, the ticked state, the spoken label —
/// is settled here so it can be tested without a screen.
public struct WatchReaderLine: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case heading(level: Int)
        case paragraph
        case bullet
        case numbered
        case checklist(checked: Bool)
        case quote
        case code
        case divider
        /// An image or attachment, shown as a line naming it.
        case media
        /// One row of a table, shown as a card: `text` is the first cell, the
        /// card's title, and the fields are the row's other filled cells.
        case tableRow(fields: [WatchTableField])
        case unknown
    }

    public let kind: Kind
    public let text: String
    public let indent: Int
    /// The bullet or `3.` drawn before the text; nil for every other kind.
    public let prefix: String?
    /// What VoiceOver reads: the text, plus the checklist state when there is one.
    public let accessibilityLabel: String
}

/// One cell under a card's title: its column's name, when it has one, and its text.
public struct WatchTableField: Equatable, Sendable {
    public let label: AttributedString?
    public let value: AttributedString
}

/// Turns parsed blocks into reader lines, one per block except a table, which
/// becomes one per row. Numbering comes from
/// `numberedIndices(in:)`, so a nested sub-list numbers from 1 and a numbered
/// list keeps counting across it, exactly as the editor does.
public func watchReaderLines(_ blocks: [EditorBlock], labels: WatchReaderLabels) -> [WatchReaderLine] {
    let numbers = numberedIndices(in: blocks)
    return blocks.enumerated().flatMap { index, block in
        if case .unknown = block.kind, let table = watchTableRows(block.text) {
            return tableLines(table)
        }
        let line = readerLine(for: block, number: numbers[index], labels: labels)
        return [
            WatchReaderLine(
                kind: line.kind, text: line.text, indent: block.indent, prefix: line.prefix,
                accessibilityLabel: line.accessibilityLabel)
        ]
    }
}

/// A table's cells, header row first, when `text` is one Markdown table; nil otherwise.
/// Docs exports a line break in a cell as a real newline, so in a table whose rows open
/// with a pipe, a line that does not open with one carries on the row above it.
private func watchTableRows(_ text: String) -> [[String]]? {
    var rows: [String] = []
    for line in text.components(separatedBy: "\n").map({ $0.trimmingCharacters(in: .whitespaces) }) {
        if let first = rows.first, first.hasPrefix("|"), !line.hasPrefix("|") {
            rows[rows.count - 1] += "\n" + line
        } else {
            rows.append(line)
        }
    }
    guard rows.count >= 2, rows[0].contains("|"), rows[1].contains("|") else { return nil }
    let header = tableCells(rows[0])
    let delimiters = tableCells(rows[1])
    guard
        delimiters.count == header.count,
        delimiters.allSatisfy({ $0.range(of: "^:?-+:?$", options: .regularExpression) != nil })
    else { return nil }
    return [header] + rows.dropFirst(2).map(tableCells)
}

/// The trimmed cells of one table row. `\|` is a pipe inside a cell; every other
/// escape stays for the inline Markdown parser.
private func tableCells(_ row: String) -> [String] {
    var cells = [""]
    var isEscaped = false
    for character in row {
        if isEscaped {
            cells[cells.count - 1] += character == "|" ? "|" : "\\" + String(character)
            isEscaped = false
        } else if character == "\\" {
            isEscaped = true
        } else if character == "|" {
            cells.append("")
        } else {
            cells[cells.count - 1].append(character)
        }
    }
    if isEscaped { cells[cells.count - 1] += "\\" }
    if row.hasPrefix("|") { cells.removeFirst() }
    if cells.count > 1, cells.last == "" { cells.removeLast() }
    return cells.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// One card per row that says something. A table with nothing under its header
/// shows the header's own cells, so its words are never lost.
private func tableLines(_ table: [[String]]) -> [WatchReaderLine] {
    let cards = table.dropFirst().compactMap { tableRowLine($0, header: table[0]) }
    return cards.isEmpty ? [tableRowLine(table[0], header: [])].compactMap { $0 } : cards
}

private func tableRowLine(_ cells: [String], header: [String]) -> WatchReaderLine? {
    func label(_ column: Int) -> String? {
        header.indices.contains(column) && !header[column].isEmpty ? header[column] : nil
    }
    let filled = cells.indices.filter { !cells[$0].isEmpty }
    guard !filled.isEmpty else { return nil }
    let spoken = filled.map { column in
        [label(column), cells[column]].compactMap { $0.map(spokenText) }.joined(separator: ": ")
    }
    return WatchReaderLine(
        kind: .tableRow(
            fields: filled.filter { $0 > 0 }.map { column in
                WatchTableField(
                    label: label(column).map(watchInlineAttributedText),
                    value: watchInlineAttributedText(cells[column]))
            }),
        text: cells[0], indent: 0, prefix: nil, accessibilityLabel: spoken.joined(separator: ", "))
}

private func readerLine(
    for block: EditorBlock, number: Int, labels: WatchReaderLabels
) -> (kind: WatchReaderLine.Kind, text: String, prefix: String?, accessibilityLabel: String) {
    switch block.kind {
    case .heading(let level):
        return (.heading(level: level), block.text, nil, block.text)
    case .paragraph:
        return (.paragraph, block.text, nil, block.text)
    case .bulletItem:
        return (.bullet, block.text, "•", block.text)
    case .numberedItem:
        return (.numbered, block.text, "\(number).", block.text)
    case .checklistItem(let checked):
        let state = checked ? labels.checked : labels.unchecked
        return (.checklist(checked: checked), block.text, nil, "\(spokenText(block.text)), \(state)")
    case .quote:
        return (.quote, block.text, nil, block.text)
    case .codeBlock:
        return (.code, block.text, nil, block.text)
    case .divider:
        return (.divider, "", nil, "")
    case .image(let alt, _):
        let name = alt.trimmingCharacters(in: .whitespacesAndNewlines)
        return (.media, name.isEmpty ? labels.image : alt, nil, name.isEmpty ? labels.image : alt)
    case .attachment(let name, _):
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return (.media, trimmed.isEmpty ? labels.attachment : name, nil, trimmed.isEmpty ? labels.attachment : name)
    case .unknown:
        return (.unknown, block.text, nil, block.text)
    }
}

/// Block text as VoiceOver should say it: the inline Markdown syntax the reader hides
/// (`**`, `*`, `` ` ``, link brackets) taken out. Also the plain text a watch tick
/// carries, so both sides compare the same string.
public func spokenText(_ markdown: String) -> String {
    guard
        let parsed = try? AttributedString(
            markdown: markdown, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
    else { return markdown }
    return String(parsed.characters)
}

/// Inline markdown (bold, italic, code, links) with its syntax hidden; plain
/// text when the parser rejects it.
public func watchInlineAttributedText(_ text: String) -> AttributedString {
    (try? AttributedString(
        markdown: text,
        options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
        ?? AttributedString(text)
}

/// A parsed watch reader line with its inline `AttributedString`, spoken text and
/// checklist ordinal precomputed once per `(markdown, language)` so checklist ticks
/// re-evaluate only tick state.
public struct WatchParsedLine: Equatable, Sendable {
    public let line: WatchReaderLine
    public let attributedText: AttributedString
    public let spokenText: String
    /// Index among the document's checklist items; nil for every other line.
    public let checklistOrdinal: Int?
}

/// The parsed representation of a watch reader document for one `(markdown, language)`.
public struct WatchParsedDocument: Equatable, Sendable {
    public let lines: [WatchParsedLine]
    public let checklistItemCount: Int
}

/// Parses Markdown blocks, inline `AttributedString`s, spoken checklist text and
/// checklist ordinals in one pass.
public func watchParsedDocument(markdown: String, labels: WatchReaderLabels) -> WatchParsedDocument {
    let readerLines = watchReaderLines(parseEditorBlocks(markdown), labels: labels)
    var nextOrdinal = 0
    let parsedLines = readerLines.map { line -> WatchParsedLine in
        switch line.kind {
        case .heading, .paragraph, .bullet, .numbered, .quote, .tableRow:
            return WatchParsedLine(
                line: line,
                attributedText: watchInlineAttributedText(line.text),
                spokenText: line.text,
                checklistOrdinal: nil)
        case .checklist:
            let attributed = watchInlineAttributedText(line.text)
            let ordinal = nextOrdinal
            nextOrdinal += 1
            return WatchParsedLine(
                line: line,
                attributedText: attributed,
                spokenText: String(attributed.characters),
                checklistOrdinal: ordinal)
        case .code, .divider, .media, .unknown:
            return WatchParsedLine(
                line: line,
                attributedText: AttributedString(line.text),
                spokenText: line.text,
                checklistOrdinal: nil)
        }
    }
    return WatchParsedDocument(lines: parsedLines, checklistItemCount: nextOrdinal)
}

/// Memoizes `watchParsedDocument` by `(markdown, language)` so tapping a checklist item
/// on the watch only re-evaluates tick state instead of re-parsing the entire document.
public final class WatchReaderParseCache {
    public struct Key: Equatable, Sendable {
        public let markdown: String
        public let language: AppLanguage

        public init(markdown: String, language: AppLanguage) {
            self.markdown = markdown
            self.language = language
        }
    }

    private var cachedKey: Key?
    private var cachedDocument: WatchParsedDocument?
    public private(set) var parseCount = 0

    public init() {}

    public func document(
        markdown: String, language: AppLanguage, labels: WatchReaderLabels
    ) -> WatchParsedDocument {
        let key = Key(markdown: markdown, language: language)
        if cachedKey == key, let cachedDocument {
            return cachedDocument
        }
        let parsed = watchParsedDocument(markdown: markdown, labels: labels)
        cachedKey = key
        cachedDocument = parsed
        parseCount += 1
        return parsed
    }
}

/// The reader's footer: how long ago the iPhone sent the snapshot, in the
/// caller's localized `format` ("Synced %@ from iPhone").
public func watchReaderSyncedText(syncedAt: Date, now: Date, locale: Locale, format: String) -> String {
    let age = RelativeDateFormatterCache.shared.string(for: syncedAt, relativeTo: now, locale: locale)
    return String(format: format, locale: locale, age)
}
