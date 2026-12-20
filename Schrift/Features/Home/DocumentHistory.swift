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

    /// The page on screen, or nil for the blank page.
    var current: Document? { cursor.map { entries[$0] } }

    var canGoBack: Bool { cursor.map { $0 > 0 } ?? !entries.isEmpty }

    var canGoForward: Bool {
        guard let cursor else { return false }
        return cursor + 1 < entries.count
    }

    /// A page was opened: the list, a link inside a document, a subpage, a new document. Opening
    /// the page already on screen only refreshes its row — it is not a step — and opening
    /// anything else drops the entries ahead of the cursor, as a browser does.
    mutating func open(_ document: Document) {
        if let cursor, entries[cursor].id == document.id {
            entries[cursor] = document
            return
        }
        if let cursor { entries.removeSubrange((cursor + 1)...) }
        entries.append(document)
        cursor = entries.count - 1
    }

    /// The page before the open one, or nil when there is none (`canGoBack` said so).
    mutating func back() -> Document? {
        guard canGoBack else { return nil }
        // From the blank page, Back reaches the newest entry.
        cursor = (cursor ?? entries.count) - 1
        return current
    }

    /// The page after the open one, or nil when there is none (`canGoForward` said so).
    mutating func forward() -> Document? {
        guard canGoForward, let cursor else { return nil }
        self.cursor = cursor + 1
        return current
    }

    /// The page was deleted. Its entry goes and nothing is opened in its place — the screen shows
    /// the blank page, as it did before the trail existed — but what is left stays reachable, so
    /// the other documents opened here are not lost with it.
    mutating func forget(_ documentID: UUID) {
        guard let removed = entries.firstIndex(where: { $0.id == documentID }) else { return }
        entries.remove(at: removed)
        guard let cursor else { return }
        if removed < cursor {
            self.cursor = cursor - 1
        } else if removed == cursor {
            self.cursor = nil
        }
    }
}
