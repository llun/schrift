import Foundation

func documentsListPath(
    isFavorite: Bool? = nil,
    isCreatorMe: Bool? = nil,
    title: String? = nil,
    ordering: String? = nil,
    page: Int? = nil,
    pageSize: Int? = nil
) -> String {
    var items: [URLQueryItem] = []
    if let isFavorite { items.append(URLQueryItem(name: "is_favorite", value: isFavorite ? "true" : "false")) }
    if let isCreatorMe { items.append(URLQueryItem(name: "is_creator_me", value: isCreatorMe ? "true" : "false")) }
    if let title { items.append(URLQueryItem(name: "title", value: title)) }
    if let ordering { items.append(URLQueryItem(name: "ordering", value: ordering)) }
    if let page { items.append(URLQueryItem(name: "page", value: String(page))) }
    if let pageSize { items.append(URLQueryItem(name: "page_size", value: String(pageSize))) }
    return "documents/" + queryStringSuffix(items)
}

/// `page` is sent only past the first page, so page 1 keeps the path it always had.
func documentsSearchPath(query: String, page: Int? = nil) -> String {
    var items = [URLQueryItem(name: "q", value: query)]
    if let page, page > 1 { items.append(URLQueryItem(name: "page", value: String(page))) }
    return "documents/search/" + queryStringSuffix(items)
}

func queryStringSuffix(_ items: [URLQueryItem]) -> String {
    guard !items.isEmpty else { return "" }
    var components = URLComponents()
    components.queryItems = items
    return "?" + (components.percentEncodedQuery ?? "")
}

/// The numeric `[major, minor, patch]` of a docs `RELEASE_VERSION`, or nil when it is
/// missing or malformed. Compares as numbers, never strings (5.10 is newer than 5.7).
/// Tagged (`v5.7.0`), prerelease (`6.0.0-rc.1`) and build-suffixed versions resolve to
/// their core release, which is the API they ship. Shared by every version-gated route
/// choice (favorites, the content save) so they cannot disagree about what a version is.
func releaseVersionComponents(_ serverVersion: String?) -> [Int]? {
    guard let version = serverVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
        version.range(
            of: #"^v?[0-9]+\.[0-9]+\.[0-9]+(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$"#,
            options: .regularExpression) != nil
    else { return nil }
    let core = version.drop(while: { $0 == "v" }).prefix(while: { $0 != "-" && $0 != "+" })
    let components = core.split(separator: ".").compactMap { Int($0) }
    guard components.count == 3 else { return nil }
    return components
}

/// Docs 5.7.0 renamed the favorites action. Unknown versions require a route probe.
func favoriteDocumentsPath(serverVersion: String?) -> String? {
    guard let components = releaseVersionComponents(serverVersion) else { return nil }
    let usesNewRoute = components[0] > 5 || (components[0] == 5 && components[1] >= 7)
    return usesNewRoute ? "documents/favorites/" : "documents/favorite_list/"
}

extension DocsAPIClient {
    public func listDocuments(
        isFavorite: Bool? = nil,
        isCreatorMe: Bool? = nil,
        title: String? = nil,
        ordering: String? = nil,
        page: Int? = nil,
        pageSize: Int? = nil
    ) async throws -> PaginatedResponse<Document> {
        try await get(
            documentsListPath(
                isFavorite: isFavorite,
                isCreatorMe: isCreatorMe,
                title: title,
                ordering: ordering,
                page: page,
                pageSize: pageSize
            ))
    }

    /// A single document's metadata. Resolves a `/docs/<uuid>/` link tapped in document
    /// content into the `Document` the app navigates to. The response carries no `content`
    /// — the pushed editor reads the body through its own content route — so this is a
    /// cheap lookup rather than a second copy of the document.
    public func document(documentID: UUID) async throws -> Document {
        try await get("documents/\(documentID.uuidString.lowercased())/")
    }

    public func favoriteDocuments() async throws -> [Document] {
        let path: String
        if let favoriteListPath {
            path = favoriteListPath
        } else {
            let config: ServerConfig?
            do {
                config = try await serverConfig()
            } catch DocsAPIError.sessionExpired {
                // The shared client has already raised reauthentication. Never hide a 401
                // behind compatibility probing, even though config is normally public.
                throw DocsAPIError.sessionExpired
            } catch {
                // Older/custom deployments may not expose config. Its availability must
                // not prevent a favorites read; a 404 below can identify the other route.
                config = nil
            }
            path = favoriteDocumentsPath(serverVersion: config?.version) ?? "documents/favorite_list/"
        }

        let resolvedPath: String
        let firstPage: PaginatedResponse<Document>
        do {
            firstPage = try await get(paginatedCollectionPath(path, page: 1, pageSize: Self.fullListPageSize))
            resolvedPath = path
        } catch let error as DocsAPIError where error == .notFound || error == .routeNotFound {
            // A collection GET has no document to delete. DRF may resolve an unregistered
            // action as a detail lookup and return a JSON 404, so both 404 forms qualify.
            // One alternate GET supports unknown releases and deployments with backports;
            // auth, permission, rate-limit, transport, decoding, and 5xx errors propagate.
            favoriteListPath = nil
            let alternate = path == "documents/favorites/" ? "documents/favorite_list/" : "documents/favorites/"
            firstPage = try await get(paginatedCollectionPath(alternate, page: 1, pageSize: Self.fullListPageSize))
            resolvedPath = alternate
        }
        favoriteListPath = resolvedPath
        return try await allDocumentPages(at: resolvedPath, firstPage: firstPage)
    }

    public func searchDocuments(query: String, page: Int? = nil) async throws -> PaginatedResponse<Document> {
        try await get(documentsSearchPath(query: query, page: page))
    }

    public func setFavorite(documentID: UUID, isFavorite: Bool) async throws {
        let path = "documents/\(documentID.uuidString.lowercased())/favorite/"
        try await sendVoid(path: path, method: isFavorite ? "POST" : "DELETE", body: nil)
    }

    /// The pages the account owns that were deleted within the server's cutoff. The server
    /// promises no order, so callers sort.
    /// `deletedAt` on a row is the earliest deletion among the page and the pages above it.
    public func deletedDocuments() async throws -> [Document] {
        try await allDocumentPages(at: "documents/trashbin/")
    }

    /// 400 when the page is not deleted, or its time is over; 404/403 when it is gone. A page
    /// whose ancestor is still deleted is restored but unreachable — see `Document.isInTrash`.
    public func restoreDocument(documentID: UUID) async throws {
        try await sendVoid(
            path: "documents/\(documentID.uuidString.lowercased())/restore/", method: "POST", body: nil)
    }

    /// The server sets the copy's title (already ending in "(copy)") and never copies who the
    /// page is shared with.
    public func duplicateDocument(documentID: UUID, withDescendants: Bool) async throws -> Document {
        let body = try JSONEncoder().encode(
            DuplicateRequest(withAccesses: false, withDescendants: withDescendants))
        return try await send(
            path: "documents/\(documentID.uuidString.lowercased())/duplicate/", method: "POST", body: body)
    }
}

private struct DuplicateRequest: Encodable {
    let withAccesses: Bool
    let withDescendants: Bool

    enum CodingKeys: String, CodingKey {
        case withAccesses = "with_accesses"
        case withDescendants = "with_descendants"
    }
}
