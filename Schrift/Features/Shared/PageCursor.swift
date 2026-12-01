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
    /// has rows beyond page 1 but no cursor, which `applyFirstPage` then resumes.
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

    /// A fresh first page landed on a list that already holds `current`. When `keepsLoadedRows`
    /// (the automatic re-check, for the same account) the fresh page replaces the first page's
    /// rows and the rows loaded beyond it stay, in their order, minus any the fresh page now
    /// carries; the cursor is kept, or resumed after the held rows when they came from the cache
    /// (`ceil(count / pageSize)` pages). Otherwise the list starts again from `fresh`.
    mutating func applyFirstPage(
        _ fresh: [Document], to current: [Document], hasMore: Bool, keepsLoadedRows: Bool
    ) -> [Document] {
        guard keepsLoadedRows else {
            reset(hasMore: hasMore)
            return fresh
        }
        let freshIDs = Set(fresh.map(\.id))
        let tail = current.dropFirst(Self.pageSize).filter { !freshIDs.contains($0.id) }
        if tail.isEmpty {
            reset(hasMore: hasMore)
        } else if !isEstablished {
            let pagesHeld = (current.count + Self.pageSize - 1) / Self.pageSize
            reset(hasMore: hasMore)
            nextPage = pagesHeld + 1
        }
        return fresh + tail
    }
}

/// `current` with `page` appended, minus any row already listed. Offset paging shifts under
/// edits, so a later page can repeat a row an earlier one carried — and a repeated id breaks `ForEach`.
func appendingPage(_ page: [Document], to current: [Document]) -> [Document] {
    var seen = Set(current.map(\.id))
    return current + page.filter { seen.insert($0.id).inserted }
}
