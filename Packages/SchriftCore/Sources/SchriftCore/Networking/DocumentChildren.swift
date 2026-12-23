import Foundation

/// One node of `documents/{id}/tree/`: a list-document row plus the level beneath it.
///
/// A node's `children` is complete only for the nodes on the path from the tree's top down to
/// the document that was asked for. Every other node — a sibling on that path — arrives with an
/// **empty** `children` while its `numchild` may well be greater than zero, so an empty array
/// here means "not part of this answer", never "this page has none". Only rows are decoded, in
/// the same tolerant shape the list endpoints' rows take (`is_favorite` absent, abilities
/// partial), so a node a server spells more thinly than a list row still decodes.
public struct DocumentTreeNode: Decodable, Sendable {
    public let document: Document
    public let children: [DocumentTreeNode]

    enum CodingKeys: String, CodingKey {
        case children
    }

    public init(from decoder: Decoder) throws {
        document = try Document(from: decoder)
        children =
            try decoder.container(keyedBy: CodingKeys.self)
            .decodeIfPresent([DocumentTreeNode].self, forKey: .children) ?? []
    }
}

extension DocsAPIClient {
    public func listChildren(documentID: UUID) async throws -> PaginatedResponse<Document> {
        try await get("documents/\(documentID.uuidString.lowercased())/children/")
    }

    /// The page's whole ancestry: one nested object rooted at the highest ancestor the signed-in
    /// account can read, carrying every ancestor down to `documentID` and, for each of those, its
    /// direct children. Older servers, a page the account cannot read and "work offline" all
    /// fail here, which the drawer treats as "no tree" rather than as an error.
    public func documentTree(documentID: UUID) async throws -> DocumentTreeNode {
        try await get("documents/\(documentID.uuidString.lowercased())/tree/")
    }

    struct CreateChildBody: Encodable {
        public let title: String
    }

    public func createChild(documentID: UUID, title: String) async throws -> Document {
        let body = try JSONEncoder().encode(CreateChildBody(title: title))
        return try await send(
            path: "documents/\(documentID.uuidString.lowercased())/children/", method: "POST", body: body)
    }
}
