import Foundation

/// What the end row of a paged list shows (`LoadMoreFooter`).
enum LoadMoreState: Equatable {
    /// Nothing: no next page, or offline (Work Offline included), where nothing loads.
    case hidden
    /// A next page exists and none is in flight: the placeholder rows, which load it once scrolled into view.
    case idle
    case loading
    /// The last attempt failed: the rows stay, and the end row offers Try again.
    case failed
}

/// Where a paged list stands past its first page: the next page to ask for, whether the server
/// said there is one, and whether one is in flight or just failed. Home's Recent list, Home's
/// inline search, Shared and Search each keep one.
///
/// The server pages by `pageSize` (`PageNumberPagination`'s default). Its `next` is read only as
/// "there is more"; the page number is counted here and the URL is never requested, because a
/// server-supplied URL must not become a request (AGENTS.md, Safety).
struct PageCursor: Equatable {
    static let pageSize = 20

    /// The page the next `loadMore` asks for.
    private(set) var nextPage = 2
    private(set) var hasMore = false
    private(set) var isLoadingMore = false
    private(set) var loadMoreFailed = false
    /// Bumped whenever the list starts again from its first page, so a page in flight for the
    /// list it replaced is dropped when it lands (`land`, `fail` and `abandon` ignore it).
    private(set) var generation = 0
    /// False until a first page has landed this session. A list served from the cache at launch
    /// has rows but no cursor; `pagesToRefetch` then counts the pages from the rows.
    private(set) var isEstablished = false

    func state(isOffline: Bool) -> LoadMoreState {
        guard hasMore, !isOffline else { return .hidden }
        if isLoadingMore { return .loading }
        return loadMoreFailed ? .failed : .idle
    }

    /// Starts again from page 1: what a pull to refresh, a new search or another account gets.
    mutating func reset(hasMore: Bool) {
        let next = generation + 1
        self = PageCursor()
        self.generation = next
        self.hasMore = hasMore
        isEstablished = true
    }

    /// Claims the next page, or nil when there is none or one is already in flight. The returned
    /// generation is handed back to `land`/`fail`/`abandon`.
    mutating func begin() -> Int? {
        guard hasMore, !isLoadingMore else { return nil }
        isLoadingMore = true
        loadMoreFailed = false
        return generation
    }

    /// The claimed page arrived. False when the list was replaced meanwhile: drop the page.
    mutating func land(generation: Int, hasMore: Bool) -> Bool {
        guard generation == self.generation else { return false }
        nextPage += 1
        self.hasMore = hasMore
        isLoadingMore = false
        return true
    }

    mutating func fail(generation: Int) {
        guard generation == self.generation else { return }
        isLoadingMore = false
        loadMoreFailed = true
    }

    /// The claimed page arrived for a list that is gone in another way (another account, an
    /// offline flip): forget the request without counting it.
    mutating func abandon(generation: Int) {
        guard generation == self.generation else { return }
        isLoadingMore = false
    }

    /// How many pages the automatic re-check fetches again: the pages loaded this session, or, for
    /// rows served from the cache, the whole pages `rowCount` fills (at least 1) — so a part page
    /// is left for the next scroll to load, rather than a page skipped.
    func pagesToRefetch(holding rowCount: Int) -> Int {
        isEstablished ? nextPage - 1 : max(rowCount / Self.pageSize, 1)
    }

    /// The list is now `pages` pages, fetched just now: the next scroll asks for the one after
    /// them, and a page in flight for the list they replaced is dropped. `hasMore` is the last
    /// page's answer, or true when a later page failed and the rest is still to load.
    mutating func restart(afterPages pages: Int, hasMore: Bool) {
        reset(hasMore: hasMore)
        nextPage = max(pages, 1) + 1
    }
}

/// `current` with `page` appended, minus any row already listed. Offset paging shifts under
/// edits, so a later page can repeat a row an earlier one carried — and a repeated id breaks `ForEach`.
func appendingPage(_ page: [Document], to current: [Document]) -> [Document] {
    var seen = Set(current.map(\.id))
    return current + page.filter { seen.insert($0.id).inserted }
}

/// Pages 2…`lastPage` of a list after its first, `first`, fetched in order and concatenated onto it
/// (repeats dropped, as `appendingPage` does). What the automatic re-check uses so the pages
/// loaded beyond the first stay and are current: no merging of a fresh first page into stale
/// rows. It stops at the first page with no next page, when `isCurrent` says the list it was for
/// is gone (a pull to refresh, another account), or at the first page that fails — the pages
/// that landed are kept and there is still more to load, so the next scroll asks for the rest.
@MainActor
func fetchFollowingPages(
    after first: PaginatedResponse<Document>, through lastPage: Int,
    isCurrent: () -> Bool,
    fetch: (Int) async throws -> PaginatedResponse<Document>
) async -> (rows: [Document], pages: Int, hasMore: Bool) {
    var rows = first.results
    var pages = 1
    var hasMore = first.next != nil
    while hasMore, pages < lastPage, isCurrent(), !Task.isCancelled {
        guard let page = try? await fetch(pages + 1) else { return (rows, pages, true) }
        rows = appendingPage(page.results, to: rows)
        pages += 1
        hasMore = page.next != nil
    }
    return (rows, pages, hasMore)
}
