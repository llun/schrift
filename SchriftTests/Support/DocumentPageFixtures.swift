import Foundation

@testable import SchriftCore

/// A distinct, readable document id per number: `pagedID(7)` is `…-000000000007`.
func pagedID(_ number: Int) -> UUID {
    UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", number))!
}

/// One page of a paged document list, as the server sends it. `numbers` are the rows (`pagedID`,
/// titled "Doc <n>", flagged pinned when in `favorites`), `count` the server's total. With `hasNext` the page carries a `next` link on
/// **another host**, which the app must never request: paging asks for `page=N` on its own server.
func documentPageFixture(_ numbers: [Int], count: Int? = nil, hasNext: Bool, favorites: Set<Int> = []) -> Data {
    let results = numbers.map { number in
        """
            {
                "id": "\(pagedID(number).uuidString.lowercased())",
                "title": "Doc \(number)",
                "excerpt": null,
                "abilities": {},
                "computed_link_reach": "restricted",
                "computed_link_role": null,
                "created_at": "2026-01-15T10:30:00Z",
                "creator": null,
                "depth": 1,
                "link_role": "reader",
                "link_reach": "restricted",
                "numchild": 0,
                "path": "0001",
                "updated_at": "2026-01-15T10:30:00Z",
                "user_role": "owner",
                "is_favorite": \(favorites.contains(number))
            }
        """
    }.joined(separator: ",\n")
    let next = hasNext ? #""https://elsewhere.example/api/v1.0/documents/?page=99""# : "null"
    return """
        {
            "count": \(count ?? numbers.count),
            "next": \(next),
            "previous": null,
            "results": [
        \(results)
            ]
        }
        """.data(using: .utf8)!
}

/// The rows of `documentPageFixture(numbers, …)`, decoded, for seeding a cache.
func pagedDocuments(_ numbers: [Int]) -> [Document] {
    // Built just above, so it always decodes.
    try! JSONDecoder.docsAPI.decode(
        PaginatedResponse<Document>.self, from: documentPageFixture(numbers, hasNext: false)
    ).results
}

/// A finished offline download of two pages: `root`, and "Downloaded child" under it.
func offlineLibrary(root: UUID, child: UUID) -> OfflineLibrary {
    func page(_ id: UUID, _ title: String, path: String) -> Document {
        Document(
            id: id, title: title, abilities: DocumentAbilities(), linkReach: .restricted, linkRole: .reader,
            isFavorite: false, depth: path.count / 7, numchild: 0, path: path, createdAt: .distantPast,
            updatedAt: .distantPast, userRole: nil, creator: nil)
    }
    var library = OfflineLibrary(state: .finished)
    library.pages = [page(root, "Root", path: "0000001"), page(child, "Downloaded child", path: "00000010000001")]
    return library
}

/// The `page` query item a request asked for: nil when it named none (page 1).
func requestedPage(_ request: URLRequest) -> Int? {
    guard let url = request.url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
    else { return nil }
    return items.first { $0.name == "page" }?.value.flatMap(Int.init)
}

/// The titles `Doc <first>` … `Doc <last>`, for comparing a list against the pages it should hold.
func pagedTitles(_ range: ClosedRange<Int>) -> [String] {
    range.map { "Doc \($0)" }
}
