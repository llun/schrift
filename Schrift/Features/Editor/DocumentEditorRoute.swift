import SwiftUI

/// A creation action's one-time editing intent. Reference identity keeps consumption shared
/// with the navigation route if SwiftUI recreates the screen; it is never persisted or inferred
/// from an empty body, a default title, or a pending-create id.
@MainActor
final class NewDocumentEntryIntent: Hashable {
    nonisolated private let id = UUID()
    private(set) var isPending = true

    func consume() -> Bool {
        guard isPending else { return false }
        isPending = false
        return true
    }

    nonisolated static func == (lhs: NewDocumentEntryIntent, rhs: NewDocumentEntryIntent) -> Bool {
        lhs.id == rhs.id
    }

    nonisolated func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }
}

/// A search result's one-time wish to open at its match. A reference, so tapping the same result
/// again asks again while a screen that is rebuilt or returned to does not.
@MainActor
final class DocumentFindIntent: Hashable {
    nonisolated private let id = UUID()
    private var query: String?

    init(query: String) { self.query = query }

    func consume() -> String? {
        defer { query = nil }
        return query
    }

    nonisolated static func == (lhs: DocumentFindIntent, rhs: DocumentFindIntent) -> Bool { lhs.id == rhs.id }
    nonisolated func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension EnvironmentValues {
    /// What the page in this screen was searched for, from its route to the canvas.
    @Entry var documentFindIntent: DocumentFindIntent?
}

/// Ordinary opens carry no intent. Only a successful creation action mints one, for both
/// compact navigation stacks and the regular-width selected detail.
struct DocumentEditorRoute: Hashable {
    let document: Document
    let entryIntent: NewDocumentEntryIntent?
    var findIntent: DocumentFindIntent?

    init(document: Document) {
        self.document = document
        self.entryIntent = nil
    }

    /// A row opened from a list that may be showing results for `searchQuery`.
    @MainActor
    init(document: Document, searchQuery: String) {
        self.init(document: document)
        if !searchQueryTerms(searchQuery).isEmpty { findIntent = DocumentFindIntent(query: searchQuery) }
    }

    @MainActor
    init(createdDocument: Document) {
        self.document = createdDocument
        self.entryIntent = NewDocumentEntryIntent()
    }
}
