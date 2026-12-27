import Foundation

// The `[[` page-link picker: typing `[[` in a block opens "Link a page" above the
// keyboard, and choosing a document replaces `[[query` with an ordinary markdown link
// to it — `[Title](https://<host>/docs/<uuid>/)`, the exact shape `isDocumentLink`
// recognises, so it draws as a page chip on both surfaces. Nothing about the result
// marks it as picker-made: it is the same link the link sheet would write by hand.
//
// Everything here is pure value code (no concurrency annotations), like the slash
// menu's filter: ranking and the picker's key/state helpers are unit-tested without
// UIKit, and the view model only wires them to its focused block and caret.

/// At most this many rows: the card sits above the keyboard and should not cover the
/// line being typed.
let pageLinkMaxResults = 6

/// The documents the picker offers for `query`, best first, at most `limit`.
///
/// Matching folds case and diacritics (`resume` finds "Résumé"), and every
/// whitespace-separated word of the query must appear in the title. Titles that start
/// with the whole query rank first, then titles with a word starting with it, then any
/// other match; within a rank the most recently updated document leads, and the title
/// breaks a tie so the order is stable. An empty query offers the most recently updated.
///
/// Excluded: `currentDocumentID` (a page linking to itself) and every repeat of an id already
/// offered — the sources overlap (a pinned document is usually in recents too), and the first
/// copy wins. An **untitled** page has no words to match, so it is offered only while nothing is
/// typed — which is where a page just created sits, and where leaving it out made it impossible
/// to link to. The row draws it as the localized "Untitled document"
/// (`LocalizationStore.documentTitle(_:)`).
func rankedPageLinkCandidates(
    query: String, documents: [Document], excluding currentDocumentID: UUID, limit: Int = pageLinkMaxResults
) -> [Document] {
    let folded = foldedForPageLinkMatch(query.trimmingCharacters(in: .whitespaces))
    let words = folded.split(whereSeparator: \.isWhitespace).map(String.init)
    var seen: Set<UUID> = [currentDocumentID]
    var ranked: [(rank: Int, document: Document, title: String)] = []
    for document in documents {
        guard seen.insert(document.id).inserted else { continue }
        let title = pageLinkTitle(of: document)
        let foldedTitle = foldedForPageLinkMatch(title)
        guard foldedTitle.isEmpty ? words.isEmpty : words.allSatisfy({ foldedTitle.contains($0) }) else {
            continue
        }
        let rank: Int
        if folded.isEmpty || foldedTitle.hasPrefix(folded) {
            rank = 0
        } else if foldedTitle.split(whereSeparator: \.isWhitespace).contains(where: { $0.hasPrefix(folded) }) {
            rank = 1
        } else {
            rank = 2
        }
        ranked.append((rank: rank, document: document, title: foldedTitle))
    }
    ranked.sort { lhs, rhs in
        if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
        if lhs.document.listUpdatedAt != rhs.document.listUpdatedAt {
            return lhs.document.listUpdatedAt > rhs.document.listUpdatedAt
        }
        return lhs.title < rhs.title
    }
    return ranked.prefix(max(0, limit)).map { $0.document }
}

/// A document's title as the picker matches it: trimmed, display-safe, bounded, and empty for an
/// untitled document — the row draws those with the localized "Untitled document" instead
/// (`LocalizationStore.documentTitle(_:)`).
func pageLinkTitle(of document: Document) -> String {
    NativeInlineObject.clippedNonEmptyDisplayText(document.title) ?? ""
}

/// The part of `title` the query matched, for the row to emphasise — the first
/// case- and diacritic-insensitive occurrence of the trimmed query, nil when there is
/// none (an empty query, or a multi-word query whose words matched apart).
func pageLinkMatchRange(in title: String, query: String) -> Range<String.Index>? {
    let trimmed = query.trimmingCharacters(in: .whitespaces)
    guard !trimmed.isEmpty else { return nil }
    return title.range(of: trimmed, options: [.caseInsensitive, .diacriticInsensitive])
}

/// A hardware-keyboard key the picker handles while it is up.
enum PageLinkPickerKey: Equatable, Sendable {
    case up
    case down
    case escape
}

/// What the picker card shows: the rows for the current query and which one Return
/// (or a hardware arrow key) acts on.
struct PageLinkPickerState: Equatable {
    let query: String
    let matches: [Document]
    /// Index into `matches`; 0 when there are none.
    let highlightedIndex: Int

    var highlighted: Document? {
        matches.indices.contains(highlightedIndex) ? matches[highlightedIndex] : nil
    }
}

/// Whether the visible picker claims `key` from the text view. Escape always closes the card;
/// Up and Down only have a row to move to when there are matches, and otherwise keep moving
/// the caret between lines.
func pageLinkPickerClaims(_ key: PageLinkPickerKey, matchCount: Int) -> Bool {
    switch key {
    case .escape: return true
    case .up, .down: return matchCount > 0
    }
}

/// The highlighted row after an arrow key, wrapping at both ends like a menu.
func movedPageLinkHighlight(_ index: Int, by key: PageLinkPickerKey, count: Int) -> Int {
    guard count > 0 else { return 0 }
    let current = min(max(0, index), count - 1)
    switch key {
    case .up: return (current - 1 + count) % count
    case .down: return (current + 1) % count
    case .escape: return current
    }
}

private func foldedForPageLinkMatch(_ string: String) -> String {
    string.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
}
