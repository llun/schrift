import Foundation

public struct PaginatedResponse<T: Decodable & Sendable>: Decodable, Sendable {
    public let count: Int
    public let next: String?
    let previous: String?
    public let results: [T]
}

/// Appends `page` (when > 1) and `page_size` onto a relative collection path.
func paginatedCollectionPath(_ path: String, page: Int, pageSize: Int) -> String {
    var items: [URLQueryItem] = []
    if page > 1 { items.append(URLQueryItem(name: "page", value: String(page))) }
    items.append(URLQueryItem(name: "page_size", value: String(pageSize)))
    return path + queryStringSuffix(items)
}

extension DocsAPIClient {
    /// Maximum `page_size` the Docs backend accepts (`PageNumberPagination.max_page_size`).
    static let fullListPageSize = 200
    /// Upper bound on pages walked in one full-list fetch so a broken server whose `next` never
    /// clears cannot loop forever.
    static let maxFullListPages = 100

    /// Walks every page of a paginated `Document` collection at `path`, starting from `firstPage`
    /// when the caller already fetched page 1 (e.g. after route probing).
    ///
    /// Never follows the server's `next` URL; builds `page=N&page_size=200` on `path` instead.
    /// All or nothing: any page failure throws so callers keep their previous rows and never
    /// cache a shortened list. Repeated ids across pages are dropped.
    func allDocumentPages(
        at path: String,
        firstPage: PaginatedResponse<Document>? = nil,
        maxPages: Int = maxFullListPages
    ) async throws -> [Document] {
        var page: PaginatedResponse<Document>
        if let firstPage {
            page = firstPage
        } else {
            page = try await get(paginatedCollectionPath(path, page: 1, pageSize: Self.fullListPageSize))
        }
        var seen = Set<UUID>()
        var rows: [Document] = []
        rows.reserveCapacity(page.results.count)
        for document in page.results where seen.insert(document.id).inserted {
            rows.append(document)
        }
        var pageNumber = 1
        while page.next != nil, !page.results.isEmpty, pageNumber < maxPages {
            try Task.checkCancellation()
            pageNumber += 1
            page = try await get(paginatedCollectionPath(path, page: pageNumber, pageSize: Self.fullListPageSize))
            for document in page.results where seen.insert(document.id).inserted {
                rows.append(document)
            }
        }
        return rows
    }
}

extension DocsAPIClient {
    /// One page of a document list, for a caller that paces its requests: the subpages of
    /// `parentID`, or the topmost pages the account can see.
    ///
    /// The top-level list requests `ordering=created_at` so edits landing mid-listing cannot shift
    /// rows across page boundaries. Sub-pages keep their server `path` order and send no `ordering`.
    public func documentListPage(under parentID: UUID?, page: Int) async throws -> PaginatedResponse<Document> {
        if let parentID {
            let path = "documents/\(parentID.uuidString.lowercased())/children/"
            return try await get(paginatedCollectionPath(path, page: page, pageSize: Self.fullListPageSize))
        }
        return try await get(
            documentsListPath(ordering: "created_at", page: page > 1 ? page : nil, pageSize: Self.fullListPageSize))
    }
}
