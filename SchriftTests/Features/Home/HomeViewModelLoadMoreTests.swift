import Observation
import XCTest

@testable import Schrift
@testable import SchriftCore

/// Loading Recent and the inline search results past their first page (`loadMoreRecent`,
/// `loadMoreSearchResults`): the cursor, the failure row, the refresh policy and the cache.
@MainActor
final class HomeViewModelLoadMoreTests: HomeViewModelTestCase {
    private let owner = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    /// The account every view model here is signed in as; a next page is only loaded for rows
    /// fetched for it.
    private lazy var signedIn = makeSignedInUser(userID: owner)

    private func makeOwnedViewModel(
        cache: DocumentCacheStore? = nil, availability: OnlineAvailability? = nil
    ) -> HomeViewModel {
        makeViewModel(cache: cache, signedInUser: signedIn, availability: availability)
    }

    /// Answers the recents feed by page from `recents`, the search by page from `search`, the
    /// favorites list with `pinned`, a pin or unpin with success, and everything else (config,
    /// `users/me`) with an empty page. Every request is recorded.
    private func stub(
        recents: @escaping @Sendable (Int) -> MockURLProtocol.Stub,
        search: @escaping @Sendable (Int) -> MockURLProtocol.Stub = { _ in ok(Data()) },
        pinned: Data? = nil,
        recorder: RequestRecorder = RequestRecorder()
    ) {
        let empty = Self.emptyFixture
        let pinned = pinned ?? empty
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            // `URL.path` drops the trailing slash.
            let path = request.url?.path ?? ""
            if path.hasSuffix("/documents/search") { return search(requestedPage(request) ?? 1) }
            if path.hasSuffix("/documents") { return recents(requestedPage(request) ?? 1) }
            if path.hasSuffix("/favorite") { return .init(statusCode: 204, headers: [:], body: Data(), error: nil) }
            if path.hasSuffix("/favorite_list") || path.hasSuffix("/favorites") { return ok(pinned) }
            return ok(empty)
        }
    }

    private nonisolated func isRecentListURL(_ url: String) -> Bool {
        url == "https://docs.example.org/api/v1.0/documents/"
            || url.hasPrefix("https://docs.example.org/api/v1.0/documents/?")
    }

    private func recentTitles(_ viewModel: HomeViewModel) -> [String] {
        viewModel.recentDocuments.map { $0.title ?? "" }
    }

    // MARK: - Recent

    func testScrollingToTheEndAppendsEachPageUntilTheServerHasNoNext() async {
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                switch page {
                case 1: ok(documentPageFixture(Array(1...20), count: 45, hasNext: true))
                case 2: ok(documentPageFixture(Array(21...40), count: 45, hasNext: true))
                default: ok(documentPageFixture(Array(41...45), count: 45, hasNext: false))
                }
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()

        await viewModel.load()
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(viewModel.recentLoadMoreState, .idle)

        await viewModel.loadMoreRecent()
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40))
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...45))
        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden, "no next page: the end row goes")

        let requests = recorder.count(ofMethod: "GET", where: isRecentListURL)
        await viewModel.loadMoreRecent()
        XCTAssertEqual(
            recorder.count(ofMethod: "GET", where: isRecentListURL), requests, "nothing past the last page")
        // `page=N` on the user's own server — never the `next` URL, which names another host.
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "elsewhere.example"), 0)
        XCTAssertEqual(recorder.count(ofMethod: "GET", where: isRecentListURL), 3)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "ordering="), 0)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1)
    }

    func testAFailedPageKeepsTheRowsAndTryAgainLoadsIt() async {
        let attempts = Counter()
        stub(recents: { page in
            if page == 1 { return ok(documentPageFixture(Array(1...20), hasNext: true)) }
            // A 500, not `networkConnectionLost`, which the client retries on its own.
            return attempts.next() == 1
                ? .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                : ok(documentPageFixture(Array(21...25), hasNext: false))
        })
        let viewModel = makeOwnedViewModel()
        await viewModel.load()

        await viewModel.loadMoreRecent()

        XCTAssertEqual(viewModel.recentLoadMoreState, .failed)
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...20), "the rows already shown stay")
        XCTAssertNil(viewModel.errorKey, "the end row says so, not the screen's error")
        XCTAssertFalse(viewModel.isOffline)

        await viewModel.loadMoreRecent()  // Try again

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...25))
        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden)
    }

    func testAPageThatLandsAfterAPullToRefreshIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let firstPages = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                if page == 1 {
                    return firstPages.next() == 1
                        ? ok(documentPageFixture(Array(1...20), hasNext: true))
                        : ok(documentPageFixture(Array(101...120), hasNext: true))
                }
                return .init(
                    statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: true),
                    error: nil, releasedBy: gate)
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        await viewModel.load()

        let late = Task { await viewModel.loadMoreRecent() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        await viewModel.refresh()
        gate.open()
        await late.value

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(101...120), "page 2 of the old list is not appended")
        // And the list starts again from page 1: the next page asked for is 2 again.
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 2)
    }

    func testOfflineAndWorkOfflineLoadNothingAndKeepEveryRowLoaded() async {
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(21...40), hasNext: true))
            }, recorder: recorder)
        let path = FakeNetworkPath(userDefaults: preferences)
        let viewModel = makeOwnedViewModel(availability: path.availability)
        await viewModel.load()
        await viewModel.loadMoreRecent()

        preferences.set(true, forKey: "schrift.workOffline")
        await viewModel.load()
        let before = recorder.methods.count
        await viewModel.loadMoreRecent()

        XCTAssertEqual(recorder.methods.count, before, "Work Offline: no request")
        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden)
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40), "every page loaded so far, from the cache")

        preferences.set(false, forKey: "schrift.workOffline")
        path.setSatisfied(false)
        await waitUntil { viewModel.availability.isOffline }
        await viewModel.loadMoreRecent()

        XCTAssertEqual(recorder.methods.count, before, "path down: no request")
        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden)
    }

    func testARowAPageRepeatsIsListedOnce() async {
        stub(recents: { page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                // Offset paging shifted: the page starts with rows the first already carried.
                : ok(documentPageFixture(Array(18...30), hasNext: false))
        })
        let viewModel = makeOwnedViewModel()
        await viewModel.load()

        await viewModel.loadMoreRecent()

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...30))
    }

    func testTheCacheKeepsEveryLoadedPageAndAColdStartResumesAfterIt() async {
        let cache = makeCache()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                switch page {
                case 1: ok(documentPageFixture(Array(1...20), hasNext: true))
                case 2: ok(documentPageFixture(Array(21...25), hasNext: true))
                default: ok(documentPageFixture(Array(26...27), hasNext: false))
                }
            }, recorder: recorder)
        let first = makeOwnedViewModel(cache: cache)
        await first.load()
        await first.loadMoreRecent()
        XCTAssertEqual(cache.loadRecentDocuments()?.map { $0.title ?? "" }, pagedTitles(1...25))

        // A relaunch: all 25 cached rows show at once. 25 rows fill one whole page, so the re-check
        // fetches page 1 only (a part page is the next scroll's), and scrolling then asks page 2.
        let relaunched = makeOwnedViewModel(cache: cache)
        XCTAssertEqual(recentTitles(relaunched), pagedTitles(1...25))
        XCTAssertEqual(relaunched.recentLoadMoreState, .hidden, "no cursor until the first page answers")
        await relaunched.load()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1, "page 1 only")
        XCTAssertEqual(recentTitles(relaunched), pagedTitles(1...20))
        await relaunched.loadMoreRecent()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 2)
        XCTAssertEqual(recentTitles(relaunched), pagedTitles(1...25))
        await relaunched.loadMoreRecent()
        XCTAssertEqual(recentTitles(relaunched), pagedTitles(1...27))
    }

    func testTwentyOneCachedRowsResumeAtPageTwo() async {
        let cache = makeCache()
        cache.saveRecentDocuments(pagedDocuments(Array(1...21)), fetchedFor: owner)
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(21...40), hasNext: false))
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()

        await viewModel.loadMoreRecent()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1)
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40))
    }

    func testLoadMoreForAnotherAccountsRowsRequestsNothing() async {
        let recorder = RequestRecorder()
        stub(recents: { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        await viewModel.load()

        signedIn.remember(UUID())  // the re-login sheet answered by someone else
        await viewModel.loadMoreRecent()

        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 0)
    }

    /// After a cookie handover whose `/users/me/` failed the account is unknown, and so is the
    /// rows' owner: the list still pages, so a fully pinned first page still reaches the rest.
    func testWithTheAccountUnknownTheEndRowStillLoads() async {
        let recorder = RequestRecorder()
        let cache = makeCache()
        stub(
            recents: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(21...40), hasNext: false))
            }, recorder: recorder)
        let viewModel = makeViewModel(cache: cache, signedInUser: makeSignedInUser(userID: nil))
        await viewModel.load()
        XCTAssertEqual(viewModel.recentLoadMoreState, .idle)

        await viewModel.loadMoreRecent()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1)
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40))
        XCTAssertNil(cache.recentDocumentsOwner(), "cached as nobody's, as the first page was")
    }

    /// Rows loaded while the account was unknown belong only to that sign-in: a re-login clears
    /// the identity (moving its epoch) and may be anyone, even before its id is learned.
    func testAnUnknownAccountsRowsFromAnEarlierSignInRequestNothing() async {
        let recorder = RequestRecorder()
        stub(recents: { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) }, recorder: recorder)
        let unknown = makeSignedInUser(userID: nil)
        let viewModel = makeViewModel(signedInUser: unknown)
        await viewModel.load()

        unknown.clear()  // a re-login whose `/users/me/` failed too
        await viewModel.loadMoreRecent()

        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 0)
    }

    /// A list with no second page to fetch checks the account too.
    func testAnAccountChangeDuringTheFirstPageDropsIt() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        let cache = makeCache()
        stub(
            recents: { _ in
                .init(
                    statusCode: 200, headers: [:], body: documentPageFixture([1, 2], hasNext: false), error: nil,
                    releasedBy: gate)
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel(cache: cache)

        let late = Task { await viewModel.load() }
        await waitUntil { recorder.urls.contains(where: self.isRecentListURL) }
        signedIn.clear()
        signedIn.remember(UUID())
        gate.open()
        await late.value

        XCTAssertEqual(recentTitles(viewModel), [])
        XCTAssertNil(cache.loadRecentDocuments(), "nor cached")
        XCTAssertFalse(viewModel.isLoading)
    }

    func testAPageInFlightAcrossAReLoginWithTheAccountUnknownIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        let cache = makeCache()
        stub(
            recents: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : .init(
                        statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                        error: nil, releasedBy: gate)
            }, recorder: recorder)
        let unknown = makeSignedInUser(userID: nil)
        let viewModel = makeViewModel(cache: cache, signedInUser: unknown)
        await viewModel.load()

        let late = Task { await viewModel.loadMoreRecent() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        unknown.clear()
        gate.open()
        await late.value

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(cache.loadRecentDocuments()?.count, 20, "nor cached")
    }

    func testAKnownAccountsRowsWithTheAccountNowUnknownRequestNothing() async {
        let recorder = RequestRecorder()
        stub(recents: { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        await viewModel.load()

        signedIn.clear()  // a sign-out or a re-login under way
        await viewModel.loadMoreRecent()

        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 0)
    }

    /// The rows change hands under a page in flight while the signed-in account does not: a failed
    /// re-check re-seeds them from a cache a landed promotion left unstamped. The page was fetched
    /// for the old rows' account and must not join these, nor stamp the cache as that account's.
    func testRowsReplacedFromAnUnstampedCacheWhileAPageIsInFlightDropIt() async {
        let gate = MockURLProtocol.ResponseGate()
        let firstPages = Counter()
        let recorder = RequestRecorder()
        let cache = makeCache()
        stub(
            recents: { page in
                if page == 1 {
                    return firstPages.next() == 1
                        ? ok(documentPageFixture(Array(1...20), hasNext: true))
                        : .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                }
                return .init(
                    statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                    error: nil, releasedBy: gate)
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()

        let late = Task { await viewModel.loadMoreRecent() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        cache.insertRecentDocument(pagedDocuments([99])[0])  // clears the cache's account stamp
        await viewModel.load()  // fails, and re-seeds from that cache
        gate.open()
        await late.value

        XCTAssertEqual(recentTitles(viewModel), ["Doc 99"] + pagedTitles(1...20))
        XCTAssertNil(cache.recentDocumentsOwner())
        XCTAssertEqual(cache.loadRecentDocuments()?.count, 21)
    }

    func testAnAccountChangeDuringLoadMoreDropsThePage() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        let cache = makeCache()
        stub(
            recents: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : .init(
                        statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                        error: nil, releasedBy: gate)
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()

        let late = Task { await viewModel.loadMoreRecent() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        signedIn.remember(UUID())
        gate.open()
        await late.value

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(cache.loadRecentDocuments()?.count, 20, "nor cached")
    }

    func testAPinnedRowOnALaterPageStaysInPinned() async {
        stub(
            recents: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(21...40), hasNext: false, favorites: [25]))
            }, pinned: documentPageFixture([25], hasNext: false, favorites: [25]))
        let viewModel = makeOwnedViewModel()
        await viewModel.load()

        await viewModel.loadMoreRecent()

        XCTAssertEqual(viewModel.pinnedDocuments.map { $0.title ?? "" }, ["Doc 25"])
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...24) + pagedTitles(26...40))
    }

    func testAnUnpinMadeHereReachesALaterPage() async throws {
        stub(
            recents: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    // Read before the unpin reached the server: still flagged pinned.
                    : ok(documentPageFixture(Array(21...40), hasNext: false, favorites: [25]))
            }, pinned: documentPageFixture([25], hasNext: false, favorites: [25]))
        let viewModel = makeOwnedViewModel()
        await viewModel.load()
        let pinned = try XCTUnwrap(viewModel.pinnedDocuments.first)
        await viewModel.toggleFavorite(pinned)
        XCTAssertTrue(viewModel.pinnedDocuments.isEmpty)

        await viewModel.loadMoreRecent()

        let row = viewModel.recentDocuments.first { $0.id == pagedID(25) }
        XCTAssertEqual(row?.isFavorite, false, "the unpin made here wins over the page's stale flag")
    }

    func testAnotherAccountStartsAgainFromThePage() async {
        let cache = makeCache()
        cache.saveRecentDocuments(pagedDocuments(Array(1...25)), fetchedFor: UUID())
        stub(recents: { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) })
        let viewModel = makeOwnedViewModel(cache: cache)

        await viewModel.load()

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...20), "another account's rows past page 1 go")
    }

    // MARK: - The automatic re-check

    /// Loads `pages` pages of `server`, applies `edit` on the server, and re-checks: Recent must be
    /// exactly what the server's first `pages` pages say now, fetched with one request per page.
    private func assertReCheck(
        pages: Int = 2, _ edit: (PagedServer) -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async {
        MockURLProtocol.reset()
        let server = PagedServer(Array(1...45))
        let recorder = RequestRecorder()
        stub(recents: { server.page($0) }, recorder: recorder)
        let cache = makeCache()
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()
        for _ in 1..<pages { await viewModel.loadMoreRecent() }
        edit(server)
        let lastPageAsks = recorder.count(ofMethod: "GET", urlContaining: "page=\(pages)")

        await viewModel.load()  // the automatic re-check (`loadIfStale`, a reconnect)

        XCTAssertEqual(recentTitles(viewModel), server.titles(pages: pages), file: file, line: line)
        XCTAssertEqual(
            cache.loadRecentDocuments()?.map { $0.title ?? "" }, server.titles(pages: pages), file: file, line: line)
        XCTAssertEqual(
            recorder.count(ofMethod: "GET", urlContaining: "page=\(pages)"), lastPageAsks + 1, file: file, line: line)
        let serverHasMore = server.titles(pages: pages + 1).count > server.titles(pages: pages).count
        XCTAssertEqual(viewModel.recentLoadMoreState, serverHasMore ? .idle : .hidden, file: file, line: line)
        await viewModel.loadMoreRecent()
        XCTAssertEqual(
            recorder.count(ofMethod: "GET", urlContaining: "page=\(pages + 1)"), serverHasMore ? 1 : 0,
            "the cursor resumes after them", file: file, line: line)
    }

    func testTheReCheckShowsEveryLoadedPageAsTheServerNowPagesIt() async {
        await assertReCheck { $0.edit(99) }  // a new document pushes Doc 20 onto page 2
        await assertReCheck { $0.edit(35) }  // a row from a later page edited to the top
        await assertReCheck { $0.delete(20) }  // the last row of page 1 deleted elsewhere
        await assertReCheck { $0.delete(10) }
        await assertReCheck { server in  // more than a page of edits
            server.edit(38)
            for number in 1...19 { server.edit(number) }
        }
        await assertReCheck(pages: 3) { server in
            for number in 21...45 { server.edit(number) }
        }
    }

    func testTheReCheckStopsAtAPageWithNoNext() async {
        let server = PagedServer(Array(1...45))
        let recorder = RequestRecorder()
        stub(recents: { server.page($0) }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        await viewModel.load()
        await viewModel.loadMoreRecent()
        await viewModel.loadMoreRecent()
        server.set(Array(1...30))  // documents deleted elsewhere: two pages now

        await viewModel.load()

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...30))
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1, "page 3 is not asked again")
        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden)
    }

    func testAFailedLaterPageLeavesTheListAsItWas() async {
        let server = PagedServer(Array(1...45))
        let failNextPage2 = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                if page == 2, failNextPage2.current == 1 {
                    _ = failNextPage2.next()
                    return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                }
                return server.page(page)
            }, recorder: recorder)
        let cache = makeCache()
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()
        await viewModel.loadMoreRecent()
        await viewModel.loadMoreRecent()
        server.edit(99)
        _ = failNextPage2.next()
        viewModel.markListStale()

        await viewModel.load()

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...45), "not shrunk to the page that landed")
        XCTAssertEqual(cache.loadRecentDocuments()?.map { $0.title ?? "" }, pagedTitles(1...45))
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1, "nothing after the failure")
        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden, "the cursor as it was: page 3 was the last")
        XCTAssertNil(viewModel.errorKey)
        // Nor marked fresh: the next passive re-check fetches again.
        let asked = recorder.count(ofMethod: "GET", where: isRecentListURL)
        await viewModel.loadIfStale()
        XCTAssertGreaterThan(recorder.count(ofMethod: "GET", where: isRecentListURL), asked)
        XCTAssertEqual(recentTitles(viewModel), server.titles(pages: 3))
    }

    /// A pull to refresh that fails lands while the re-check's last page is still in flight: the
    /// re-check is superseded after its pages landed and must still give the cursor back.
    func testAPullThatFailsDuringAReCheckFreesTheEndRow() async {
        let server = PagedServer(Array(1...45))
        let gate = MockURLProtocol.ResponseGate()
        let page1Asks = Counter()
        let page2Asks = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                if page == 1, page1Asks.next() == 3 {
                    return .init(statusCode: 500, headers: [:], body: Data(), error: nil)  // the pull
                }
                let answer = server.page(page)
                guard page == 2, page2Asks.next() == 2 else { return answer }
                return .init(statusCode: 200, headers: [:], body: answer.body, error: nil, releasedBy: gate)
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        await viewModel.load()
        await viewModel.loadMoreRecent()

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        await viewModel.refresh()  // fails
        gate.open()
        await reCheck.value

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40))
        XCTAssertEqual(viewModel.recentLoadMoreState, .idle, "not stuck on the placeholder rows")
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1, "the next scroll loads")
    }

    /// "Couldn't load more" survives a re-check that was cut short: the end row is as it was.
    func testACutShortReCheckKeepsCouldNotLoadMore() async {
        let server = PagedServer(Array(1...45))
        let page2Asks = Counter()
        stub(recents: { page in
            if page == 3 || (page == 2 && page2Asks.next() == 2) {
                return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
            }
            return server.page(page)
        })
        let viewModel = makeOwnedViewModel()
        await viewModel.load()
        await viewModel.loadMoreRecent()
        await viewModel.loadMoreRecent()
        XCTAssertEqual(viewModel.recentLoadMoreState, .failed)

        await viewModel.load()  // its page 2 fails

        XCTAssertEqual(viewModel.recentLoadMoreState, .failed)
    }

    /// The passive re-check runs in the list's `.task(id:)`, which a tab switch cancels mid-way.
    func testACancelledReCheckLeavesTheListAsItWas() async {
        let server = PagedServer(Array(1...45))
        let gate = MockURLProtocol.ResponseGate()
        let holdPage2 = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                guard page == 2, holdPage2.current == 1 else { return server.page(page) }
                let answer = server.page(2)
                return .init(
                    statusCode: answer.statusCode, headers: [:], body: answer.body, error: nil, releasedBy: gate)
            }, recorder: recorder)
        let cache = makeCache()
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()
        await viewModel.loadMoreRecent()
        server.edit(99)
        _ = holdPage2.next()

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        reCheck.cancel()
        gate.open()
        await reCheck.value

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40))
        XCTAssertEqual(cache.loadRecentDocuments()?.map { $0.title ?? "" }, pagedTitles(1...40))
        XCTAssertEqual(viewModel.recentLoadMoreState, .idle, "the cursor is free again")
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1, "it resumes where it was")
    }

    /// A next page in flight when a re-check starts would otherwise land mid-re-fetch and be
    /// appended and cached, only to be dropped when the re-check restarts the cursor.
    func testAReCheckDropsALoadMoreInFlight() async {
        let server = PagedServer(Array(1...45))
        let holdPage3 = MockURLProtocol.ResponseGate()
        let holdPage2 = MockURLProtocol.ResponseGate()
        let page2Asks = Counter()
        let page3Asks = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                let answer = server.page(page)
                if page == 3, page3Asks.next() == 1 {
                    return .init(statusCode: 200, headers: [:], body: answer.body, error: nil, releasedBy: holdPage3)
                }
                if page == 2, page2Asks.next() == 2 {
                    return .init(statusCode: 200, headers: [:], body: answer.body, error: nil, releasedBy: holdPage2)
                }
                return answer
            }, recorder: recorder)
        let cache = makeCache()
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()
        await viewModel.loadMoreRecent()
        let loadMore = Task { await viewModel.loadMoreRecent() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=3") == 1 }

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        holdPage3.open()  // the next page lands while the re-check is fetching page 2
        await loadMore.value
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40), "not appended")
        XCTAssertEqual(cache.loadRecentDocuments()?.count, 40, "nor cached")
        holdPage2.open()
        await reCheck.value

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40))
        XCTAssertEqual(viewModel.recentLoadMoreState, .idle)
    }

    func testAReCheckCutOffByAPullToRefreshDropsTheRest() async {
        let server = PagedServer(Array(1...45))
        let gate = MockURLProtocol.ResponseGate()
        let holdPage2 = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                guard page == 2, holdPage2.current == 1 else { return server.page(page) }
                let answer = server.page(2)
                return .init(
                    statusCode: answer.statusCode, headers: [:], body: answer.body, error: nil, releasedBy: gate)
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        await viewModel.load()
        await viewModel.loadMoreRecent()
        await viewModel.loadMoreRecent()
        _ = holdPage2.next()

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        server.edit(99)
        await viewModel.refresh()
        gate.open()
        await reCheck.value

        XCTAssertEqual(recentTitles(viewModel), server.titles(pages: 1), "the pull's page 1 alone")
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1, "the re-check went no further")
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 3, "the next scroll asks page 2")
    }

    func testPullToRefreshFetchesThePageOnly() async {
        let server = PagedServer(Array(1...45))
        let recorder = RequestRecorder()
        stub(recents: { server.page($0) }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        await viewModel.load()
        await viewModel.loadMoreRecent()

        await viewModel.refresh()

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1)
        XCTAssertEqual(viewModel.recentLoadMoreState, .idle)
    }

    /// An unstamped cache re-seeded after a re-login is not this sign-in's, though the identity is
    /// unknown on both sides: a failed load re-seeds it, and nothing may page from it.
    func testAnUnstampedCacheReSeededAfterAReLoginOwnsNothing() async {
        let failFirstPages = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                if page == 1, failFirstPages.current > 0 {
                    return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                }
                return ok(documentPageFixture(Array((page - 1) * 20 + 1...page * 20), hasNext: true))
            }, recorder: recorder)
        let unknown = makeSignedInUser(userID: nil)
        let cache = makeCache()
        let viewModel = makeViewModel(cache: cache, signedInUser: unknown)
        await viewModel.load()
        XCTAssertNil(cache.recentDocumentsOwner())
        unknown.clear()  // the re-login sheet answered by someone whose id is not learned either
        _ = failFirstPages.next()

        await viewModel.load()  // fails, re-seeding from the cache

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(viewModel.recentLoadMoreState, .hidden)
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 0)
    }

    func testAnUnknownAccountsRowsStillPageOnceTheIdIsLearnedInTheSameSignIn() async {
        let recorder = RequestRecorder()
        stub(
            recents: { page in ok(documentPageFixture(Array((page - 1) * 20 + 1...page * 20), hasNext: true)) },
            recorder: recorder)
        let unknown = makeSignedInUser(userID: nil)
        let viewModel = makeViewModel(signedInUser: unknown)
        await viewModel.load()

        unknown.remember(owner)  // `/users/me/` answers later, in the same sign-in
        await viewModel.loadMoreRecent()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1)
        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...40))
    }

    /// Home is built inside a view's body (`RootView`). Reading observed state there and then
    /// writing it invalidates that body and rebuilds everything under it, network monitor
    /// included. Built from a stamped and an unstamped cache, it must not read the rows.
    func testBuildingItFromTheCacheReadsNoRowsItWrites() {
        for owner in [owner, nil] as [UUID?] {
            let cache = makeCache()
            cache.saveRecentDocuments(pagedDocuments(Array(1...20)), fetchedFor: owner)
            let changes = Counter()
            var built: HomeViewModel?
            withObservationTracking {
                built = makeOwnedViewModel(cache: cache)
            } onChange: {
                _ = changes.next()
            }
            // A row change the body would see only if building it had read the rows.
            built?.fetchedRecentDocuments = []
            XCTAssertEqual(changes.current, 0, "owner \(String(describing: owner))")
        }
    }

    // MARK: - Inline search results

    func testInlineSearchLoadsTheNextPageOfTheSameQuery() async {
        let recorder = RequestRecorder()
        let empty = Self.emptyFixture
        stub(
            recents: { _ in ok(empty) },
            search: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(21...30), hasNext: false))
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        viewModel.searchQuery = "Road map"
        await viewModel.search()
        XCTAssertEqual(viewModel.searchLoadMoreState, .idle)

        await viewModel.loadMoreSearchResults()

        XCTAssertEqual(viewModel.searchResults.map { $0.title ?? "" }, pagedTitles(1...30))
        XCTAssertEqual(viewModel.searchLoadMoreState, .hidden)
        XCTAssertEqual(
            recorder.count(ofMethod: "GET", urlContaining: "documents/search/?q=Road%20map&page=2"), 1)
    }

    func testAnAccountChangeDuringAnInlineSearchDropsItsRows() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        let empty = Self.emptyFixture
        stub(
            recents: { _ in ok(empty) },
            search: { _ in
                .init(
                    statusCode: 200, headers: [:], body: documentPageFixture([1, 2], hasNext: false), error: nil,
                    releasedBy: gate)
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        viewModel.searchQuery = "Road map"

        let late = Task { await viewModel.search() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "documents/search/") == 1 }
        signedIn.clear()
        signedIn.remember(UUID())
        gate.open()
        await late.value

        XCTAssertEqual(viewModel.searchResults.count, 0)
        XCTAssertFalse(viewModel.isSearching)
    }

    /// Going offline replaces the server's rows with this device's: no Load more is left over
    /// them for the old server query's next page.
    func testOfflineSearchLeavesNoServerPageToLoad() async {
        let empty = Self.emptyFixture
        stub(
            recents: { _ in ok(empty) },
            search: { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) })
        let viewModel = makeOwnedViewModel()
        viewModel.searchQuery = "Road map"
        await viewModel.search()
        XCTAssertEqual(viewModel.searchLoadMoreState, .idle)

        preferences.set(true, forKey: "schrift.workOffline")
        await viewModel.search()
        preferences.set(false, forKey: "schrift.workOffline")

        XCTAssertEqual(viewModel.searchLoadMoreState, .hidden)
    }

    func testInlineSearchFailureKeepsTheRowsAndAPageForAnOldQueryIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let pageTwos = Counter()
        let recorder = RequestRecorder()
        let empty = Self.emptyFixture
        stub(
            recents: { _ in ok(empty) },
            search: { page in
                if page == 1 { return ok(documentPageFixture(Array(1...20), hasNext: true)) }
                if pageTwos.next() == 1 { return .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
                return .init(
                    statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                    error: nil, releasedBy: gate)
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        viewModel.searchQuery = "Road"
        await viewModel.search()

        await viewModel.loadMoreSearchResults()
        XCTAssertEqual(viewModel.searchLoadMoreState, .failed)
        XCTAssertEqual(viewModel.searchResults.count, 20)
        XCTAssertNil(viewModel.errorKey)

        let late = Task { await viewModel.loadMoreSearchResults() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        viewModel.searchQuery = "Road map"
        await viewModel.search()
        gate.open()
        await late.value

        XCTAssertEqual(
            viewModel.searchResults.map { $0.title ?? "" }, pagedTitles(1...20), "the old query's page is dropped")
        XCTAssertEqual(viewModel.searchLoadMoreState, .idle)
    }

    func testInlineSearchTypoBackspacedKeepsTheLoadedPagesAndTheEndRow() async {
        let empty = Self.emptyFixture
        let recorder = RequestRecorder()
        stub(
            recents: { _ in ok(empty) },
            search: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(21...40), hasNext: true))
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        viewModel.searchQuery = "report"
        await viewModel.search()
        await viewModel.loadMoreSearchResults()

        // "reports", backspaced inside the debounce: only "report" is asked again.
        viewModel.searchQuery = "reports"
        let typo = Task { await viewModel.search() }
        await waitUntil { viewModel.isSearching }  // "reports" is in its debounce
        viewModel.searchQuery = "report"
        await viewModel.search()
        await typo.value

        XCTAssertEqual(viewModel.searchResults.map { $0.title ?? "" }, pagedTitles(1...40))
        XCTAssertEqual(viewModel.searchLoadMoreState, .idle)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 2, "both pages asked again")
    }
}

private func ok(_ body: Data) -> MockURLProtocol.Stub {
    .init(statusCode: 200, headers: [:], body: body, error: nil)
}
