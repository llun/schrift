import Foundation

/// The documents opened in one split view, oldest first, and where the open one sits — what the
/// document toolbar's Back and Forward walk (and the Mac's ⌘[ / ⌘]).
///
/// The regular-width split view replaces the page rather than pushing it, so a link followed
/// inside a document and a row tapped in the list both arrive at the same place. The trail is
/// what makes the difference between them recoverable. It is per split view (per window on the
/// Mac), never per document: the compact stack keeps its own back button.
struct DocumentHistory: Equatable {
    private(set) var entries: [Document] = []
    /// Where the open page sits in `entries`; nil shows the blank page — nothing opened yet, or
    /// the open page was deleted.
    private(set) var cursor: Int?
    /// With the blank page showing, how many entries lie behind it: Back reaches the one before,
    /// Forward the one at this index.
    private var blankPosition = 0

    /// The page on screen, or nil for the blank page.
    var current: Document? { cursor.map { entries[$0] } }

    var canGoBack: Bool { (cursor ?? blankPosition) > 0 }

    var canGoForward: Bool { cursor.map { $0 + 1 } ?? blankPosition < entries.count }

    /// A page was opened: the list, a link inside a document, a subpage, a new document. Opening
    /// the page already on screen only refreshes its row — it is not a step — and opening
    /// anything else drops the entries ahead of the cursor, as a browser does.
    mutating func open(_ document: Document) {
        if let cursor, entries[cursor].id == document.id {
            entries[cursor] = document
            return
        }
        entries.removeSubrange((cursor.map { $0 + 1 } ?? blankPosition)...)
        entries.append(document)
        cursor = entries.count - 1
    }

    /// The page before the open one, or nil when there is none (`canGoBack` said so).
    mutating func back() -> Document? {
        guard canGoBack else { return nil }
        cursor = (cursor ?? blankPosition) - 1
        return current
    }

    /// The page after the open one, or nil when there is none (`canGoForward` said so).
    mutating func forward() -> Document? {
        guard canGoForward else { return nil }
        cursor = cursor.map { $0 + 1 } ?? blankPosition
        return current
    }

    /// The page was deleted. Every entry of it goes and nothing is opened in its place — the
    /// screen shows the blank page, as it did before the trail existed — but what is left stays
    /// reachable from where it stood, so Back still reaches the page it was opened from.
    mutating func forget(_ documentID: UUID) {
        let position = cursor ?? blankPosition
        let wasOpen = cursor.map { entries[$0].id == documentID } ?? false
        let removedBefore = entries[..<min(position, entries.count)].filter { $0.id == documentID }.count
        entries.removeAll { $0.id == documentID }
        // Two copies of one page left side by side would make a Back step that goes nowhere.
        var kept: [Document] = []
        var newPosition = position - removedBefore
        for (index, entry) in entries.enumerated() {
            if let last = kept.last, last.id == entry.id {
                if index < newPosition { newPosition -= 1 }
                continue
            }
            kept.append(entry)
        }
        entries = kept
        if wasOpen || cursor == nil {
            cursor = nil
            blankPosition = min(newPosition, entries.count)
        } else {
            cursor = min(newPosition, entries.count - 1)
        }
    }
}
