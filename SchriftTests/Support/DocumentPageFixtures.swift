import Foundation

@testable import Schrift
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

/// A server's `-updated_at` document list, paged by 20 as the real one pages it, which a test edits
/// between requests: an edit moves a document to the top, a deletion removes it. What a re-check
/// should show is then simply what the server's pages say now (`titles(pages:)`).
final class PagedServer: @unchecked Sendable {
    private let lock = NSLock()
    private var order: [Int]

    init(_ order: [Int]) {
        self.order = order
    }

    func edit(_ number: Int) {
        lock.withLock {
            order.removeAll { $0 == number }
            order.insert(number, at: 0)
        }
    }

    func delete(_ number: Int) {
        lock.withLock { order.removeAll { $0 == number } }
    }

    func set(_ order: [Int]) {
        lock.withLock { self.order = order }
    }

    /// Page `number` as the server would answer it now, with the total and a `next` when more follow.
    func page(_ number: Int) -> MockURLProtocol.Stub {
        let (rows, total) = lock.withLock {
            (Array(order.dropFirst((number - 1) * PageCursor.pageSize).prefix(PageCursor.pageSize)), order.count)
        }
        return .init(
            statusCode: 200, headers: [:],
            body: documentPageFixture(rows, count: total, hasNext: number * PageCursor.pageSize < total), error: nil)
    }

    /// The titles the server's first `pages` pages hold now.
    func titles(pages: Int) -> [String] {
        lock.withLock { order.prefix(pages * PageCursor.pageSize).map { "Doc \($0)" } }
    }
}
