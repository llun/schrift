import Foundation

@testable import Schrift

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
