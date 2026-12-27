import Foundation

/// Where a moved document lands relative to the target, in django-treebeard's own vocabulary.
///
/// The backend validates these against `MoveNodePositionChoices`, so the raw values are the
/// wire strings rather than anything the app is free to spell its own way. Only two are used
/// today — see `DocumentActions.move` — but the set is the server's, and narrowing it here
/// would just move the next caller's decision into a different file.
public enum DocumentMovePosition: String, Sendable {
    case firstChild = "first-child"
    case lastChild = "last-child"
    case firstSibling = "first-sibling"
    case lastSibling = "last-sibling"
    case left
    case right
}

extension DocsAPIClient {
    /// The move request body.
    ///
    /// `targetDocumentId` is a **String**, not a `UUID`: `UUID`'s own `Codable` conformance
    /// emits the uppercase form, and the backend wants lowercase everywhere — the same rule
    /// every path in this layer follows. Encoding goes through a bare `JSONEncoder` with no key
    /// strategy, so the snake_case mapping has to be spelled out.
    struct MoveDocumentBody: Encodable {
        let targetDocumentId: String
        public let position: String

        enum CodingKeys: String, CodingKey {
            case targetDocumentId = "target_document_id"
            case position
        }
    }

    /// Move a document — and, server-side, its whole subtree in one atomic transaction — to a
    /// new place in the tree.
    ///
    /// `position` decides what `targetDocumentID` means: a child position files the document
    /// *under* the target, a sibling position files it *beside* it, which is the only way to
    /// promote a document to the top level (there is no "no parent" target — a root is named
    /// instead, and every root is a sibling of every other).
    ///
    /// The response is a `{"message": …}` acknowledgement with nothing worth decoding, so this
    /// goes through `sendVoid`. Refusals answer 403 (`{"detail": …}`) or 400
    /// (`{"target_document_id": …}`), recorded in `APIDiagnosticsLog` so the picker can quote the
    /// server's explanation.
    public func moveDocument(
        documentID: UUID, targetDocumentID: UUID, position: DocumentMovePosition
    ) async throws {
        let body = try JSONEncoder().encode(
            MoveDocumentBody(
                targetDocumentId: targetDocumentID.uuidString.lowercased(),
                position: position.rawValue))
        try await sendVoid(
            path: "documents/\(documentID.uuidString.lowercased())/move/", method: "POST", body: body)
    }
}
