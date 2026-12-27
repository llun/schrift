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
    public let readOnlyHint: String

    public init(
        image: String, attachment: String, checked: String, unchecked: String,
        pending: String = "", readOnlyHint: String = ""
    ) {
        self.image = image
        self.attachment = attachment
        self.checked = checked
        self.unchecked = unchecked
        self.pending = pending
        self.readOnlyHint = readOnlyHint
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
    /// True only when the row should render as an interactive button.
    public let isInteractive: Bool
    public let accessibilityLabel: String
    /// Non-nil for read-only rows, telling VoiceOver to open the page on the iPhone.
    public let accessibilityHint: String?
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
    let pendingSuffix = isPending && canTick && !labels.pending.isEmpty ? ", \(labels.pending)" : ""
    let label = "\(text), \(state)\(pendingSuffix)"
    let checkboxStyle: WatchChecklistPresentation.CheckboxStyle =
        switch (canTick, checked) {
        case (true, true): .interactiveChecked
        case (true, false): .interactiveUnchecked
        case (false, true): .readOnlyChecked
        case (false, false): .readOnlyUnchecked
        }
    return WatchChecklistPresentation(
        checkboxStyle: checkboxStyle,
        isInteractive: canTick,
        accessibilityLabel: label,
        accessibilityHint: canTick || labels.readOnlyHint.isEmpty ? nil : labels.readOnlyHint)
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

/// Turns parsed blocks into reader lines. Numbering comes from
/// `numberedIndices(in:)`, so a nested sub-list numbers from 1 and a numbered
/// list keeps counting across it, exactly as the editor does.
public func watchReaderLines(_ blocks: [EditorBlock], labels: WatchReaderLabels) -> [WatchReaderLine] {
    let numbers = numberedIndices(in: blocks)
    return blocks.enumerated().map { index, block in
        let line = readerLine(for: block, number: numbers[index], labels: labels)
        return WatchReaderLine(
            kind: line.kind, text: line.text, indent: block.indent, prefix: line.prefix,
            accessibilityLabel: line.accessibilityLabel)
    }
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
        case .heading, .paragraph, .bullet, .numbered, .quote:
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
