import Foundation

// The pure half of the "In this document" sheet: the heading outline built from an open document's
// blocks, find over the blocks' plain text, the per-section match counts, and the previous/next
// stepping. Nothing here touches SwiftUI, so every rule is unit-testable.
//
// This is about the document that is *open*. `PagesTreeDrawer` is about the other pages around it.

/// One heading in the outline.
struct OutlineItem: Identifiable, Equatable, Sendable {
    /// 1...3. Deeper markdown headings are body text as far as the outline goes.
    let level: Int
    /// The heading as the reader sees it (inline markdown stripped, trimmed). Never empty: a
    /// heading with no text is nothing to jump to and is left out of the outline.
    let title: String
    /// The heading's block — the id the reading surface and the editing canvas both scroll by.
    let blockID: UUID
    /// How many matches sit in this heading's section, the heading itself included. A section runs
    /// to the next heading of the same or a shallower level, so a parent counts the matches under
    /// its sub-headings too. Zero while no query is active.
    var matchCount: Int

    var id: UUID { blockID }
}

/// The deepest heading level the outline lists.
let maxOutlineHeadingLevel = 3

/// The text of `block` as a reader sees it, which is what find matches against.
///
/// Inline markdown is stripped with the same scanner the editor and the save path use
/// (`InlineMarkdown.layout`), so a match never depends on `**`, a link's URL or a backslash
/// escape. A code block and markdown the editor does not model are taken verbatim. A photo has no
/// visible text and an attachment shows only its file name.
func outlinePlainText(of block: EditorBlock) -> String {
    switch block.kind {
    case .heading, .paragraph, .bulletItem, .numberedItem, .checklistItem, .quote:
        let source = block.text as NSString
        return InlineMarkdown.layout(of: block.text).spans
            .map { source.substring(with: $0.range) }
            .joined()
    case .codeBlock, .unknown:
        return block.text
    case .attachment(let name, _):
        return name
    case .image, .divider:
        return ""
    }
}

/// A find match: the block, and where the query sits inside its displayed text.
struct FindMatch: Hashable, Sendable {
    let blockID: UUID
    /// The query's range in the block's displayed text, in UTF-16 offsets.
    let range: Range<Int>
}

/// What find asks the canvas to mark: every match in document order, and which one is current.
struct FindHighlights: Equatable, Sendable {
    let matches: [FindMatch]
    let currentIndex: Int?

    static let empty = FindHighlights(matches: [], currentIndex: nil)
}

/// Every non-overlapping occurrence of `query` in `text`, in UTF-16 offsets, matched the same way
/// across find: case- and diacritic-insensitive, trimmed.
func findMatchRanges(in text: String, query: String) -> [Range<Int>] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else { return [] }
    return findMatchRanges(in: text, needle: needle, limit: .max)
}

private func findMatchRanges(in text: String, needle: String, limit: Int) -> [Range<Int>] {
    var ranges: [Range<Int>] = []
    var searchStart = text.startIndex
    var utf16Cursor = text.utf16.startIndex
    var utf16Offset = 0
    while ranges.count < limit, searchStart < text.endIndex,
        let found = text.range(
            of: needle, options: [.caseInsensitive, .diacriticInsensitive], range: searchStart..<text.endIndex)
    {
        // Guard against zero-length matches (e.g. a bare combining mark under diacritic-insensitive
        // search) so the loop always advances and never emits empty ranges.
        guard found.lowerBound < found.upperBound else {
            if found.lowerBound < text.endIndex {
                searchStart = text.index(after: found.lowerBound)
                continue
            }
            break
        }
        if let lower = found.lowerBound.samePosition(in: text.utf16),
            let upper = found.upperBound.samePosition(in: text.utf16),
            lower < upper
        {
            utf16Offset += text.utf16.distance(from: utf16Cursor, to: lower)
            let start = utf16Offset
            utf16Offset += text.utf16.distance(from: lower, to: upper)
            let end = utf16Offset
            utf16Cursor = upper
            ranges.append(start..<end)
        }
        searchStart = found.upperBound
    }
    return ranges
}

/// Every non-overlapping occurrence of `query` across `blocks`, in document order.
///
/// Case- and diacritic-insensitive (`cafe` finds `Café`), and the query is trimmed. A blank query
/// finds nothing rather than everything. A card block (table, media, source, column group — listed
/// in `cardBlockIDs`, or an attachment leaf) stays one match because nothing inside it can be
/// marked or scrolled to; prose and code blocks count every occurrence.
func findMatches(
    in blocks: [EditorBlock], query: String, cardBlockIDs: Set<UUID> = []
) -> [FindMatch] {
    let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !needle.isEmpty else { return [] }
    var matches: [FindMatch] = []
    for block in blocks {
        let isCard = cardBlockIDs.contains(block.id) || isCardBlock(block)
        let ranges = findMatchRanges(in: outlinePlainText(of: block), needle: needle, limit: isCard ? 1 : .max)
        for range in ranges {
            matches.append(FindMatch(blockID: block.id, range: range))
        }
    }
    return matches
}

/// What to find in a page opened from a search for `query`: the words as typed, else the first of
/// them the page's text holds (search matches each term on its own). Nil when only the title matched.
func openingFindQuery(for query: String, in blocks: [EditorBlock], cardBlockIDs: Set<UUID> = []) -> String? {
    ([query.trimmingCharacters(in: .whitespacesAndNewlines)] + searchQueryTerms(query)).first {
        !findMatches(in: blocks, query: $0, cardBlockIDs: cardBlockIDs).isEmpty
    }
}

private func isCardBlock(_ block: EditorBlock) -> Bool {
    switch block.kind {
    case .attachment, .image, .divider:
        return true
    case .heading, .paragraph, .bulletItem, .numberedItem, .checklistItem, .quote, .codeBlock, .unknown:
        return false
    }
}

/// The document's outline: its level 1...3 headings in order, each carrying how many of `matches`
/// fall in its section.
///
/// A heading with no text is not listed, but it still ends the section above it — the reader sees a
/// gap there, so a match below it is not "in" the previous heading's section. Matches before the
/// first heading belong to no section.
func buildOutline(blocks: [EditorBlock], matches: [FindMatch] = []) -> [OutlineItem] {
    var countsByBlock: [UUID: Int] = [:]
    for match in matches { countsByBlock[match.blockID, default: 0] += 1 }
    var items: [OutlineItem] = []
    // Indices into `items` of the headings whose section is still open, shallowest first.
    var open: [Int] = []
    for block in blocks {
        if case .heading(let level) = block.kind, (1...maxOutlineHeadingLevel).contains(level) {
            while let last = open.last, items[last].level >= level { open.removeLast() }
            let title = outlinePlainText(of: block).trimmingCharacters(in: .whitespacesAndNewlines)
            if !title.isEmpty {
                items.append(OutlineItem(level: level, title: title, blockID: block.id, matchCount: 0))
                open.append(items.count - 1)
            }
        }
        if let count = countsByBlock[block.id] {
            for index in open { items[index].matchCount += count }
        }
    }
    return items
}

/// The index in `matches` for `current` after the document may have refreshed: exact match first,
/// else the nearest occurrence in the same block (survives text shifting earlier in that block),
/// else the first match, or nil when nothing matches.
func resolvedMatchIndex(for current: FindMatch?, in matches: [FindMatch]) -> Int? {
    guard !matches.isEmpty else { return nil }
    guard let current else { return 0 }
    if let exact = matches.firstIndex(of: current) { return exact }
    if let nearest = matches.indices
        .filter({ matches[$0].blockID == current.blockID })
        .min(by: {
            abs(matches[$0].range.lowerBound - current.range.lowerBound)
                < abs(matches[$1].range.lowerBound - current.range.lowerBound)
        })
    {
        return nearest
    }
    return 0
}

/// The index to land on after stepping `step` (+1 next, -1 previous) through `count` matches,
/// wrapping at both ends. With no current match yet, next lands on the first and previous on the
/// last. Nil when there is nothing to step through.
func steppedMatchIndex(from current: Int?, by step: Int, count: Int) -> Int? {
    guard count > 0 else { return nil }
    guard let current, (0..<count).contains(current) else { return step >= 0 ? 0 : count - 1 }
    return ((current + step) % count + count) % count
}
