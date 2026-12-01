import XCTest

@testable import Schrift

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

        let requests = recorder.count(ofMethod: "GET", urlContaining: "/documents/?")
        await viewModel.loadMoreRecent()
        XCTAssertEqual(
            recorder.count(ofMethod: "GET", urlContaining: "/documents/?"), requests, "nothing past the last page")
        // `page=N` on the user's own server — never the `next` URL, which names another host.
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "elsewhere.example"), 0)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "docs.example.org/api/v1.0/documents/?"), 3)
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

    func testTheAutomaticReCheckKeepsTheRowsBeyondThePageAndPullToRefreshDoesNot() async {
        let firstPages = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                switch page {
                case 1:
                    // A new document on top pushes Doc 20 off the first page; it is kept.
                    return firstPages.next() == 1
                        ? ok(documentPageFixture(Array(1...20), hasNext: true))
                        : ok(documentPageFixture([99] + Array(1...19), hasNext: true))
                case 2: return ok(documentPageFixture(Array(21...40), hasNext: true))
                default: return ok(documentPageFixture(Array(41...42), hasNext: false))
                }
            }, recorder: recorder)
        let viewModel = makeOwnedViewModel()
        await viewModel.load()
        await viewModel.loadMoreRecent()

        await viewModel.load()  // the automatic re-check (`loadIfStale`, a reconnect)

        XCTAssertEqual(recentTitles(viewModel), ["Doc 99"] + pagedTitles(1...40))
        // The cursor is kept: the next page is 3.
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1)

        await viewModel.refresh()

        XCTAssertEqual(recentTitles(viewModel), ["Doc 99"] + pagedTitles(1...19), "pull to refresh starts again")
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 2)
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

        // A relaunch: 25 cached rows fill one whole page, so once page 1 says there is more, page 2
        // is asked for again (its repeats dropped) rather than skipping to page 3.
        let relaunched = makeOwnedViewModel(cache: cache)
        XCTAssertEqual(recentTitles(relaunched), pagedTitles(1...25))
        XCTAssertEqual(relaunched.recentLoadMoreState, .hidden, "no cursor until the first page answers")
        await relaunched.load()
        XCTAssertEqual(recentTitles(relaunched), pagedTitles(1...25))
        await relaunched.loadMoreRecent()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 2)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 0)
        XCTAssertEqual(recentTitles(relaunched), pagedTitles(1...25))
        await relaunched.loadMoreRecent()
        XCTAssertEqual(recentTitles(relaunched), pagedTitles(1...27))
    }

    func testARowEditedFromALaterPageDoesNotTakeTheRowsBeforeItWithIt() async {
        let firstPages = Counter()
        let recorder = RequestRecorder()
        stub(
            recents: { page in
                switch page {
                case 1:
                    // Doc 35 was edited, so it now leads the first page.
                    return firstPages.next() == 1
                        ? ok(documentPageFixture(Array(1...20), hasNext: true))
                        : ok(documentPageFixture([35] + Array(1...19), hasNext: true))
                case 2: return ok(documentPageFixture(Array(21...40), hasNext: true))
                default: return ok(documentPageFixture(Array(41...42), hasNext: false))
                }
            }, recorder: recorder)
        let cache = makeCache()
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()
        await viewModel.loadMoreRecent()

        await viewModel.load()

        let expected = ["Doc 35"] + pagedTitles(1...34) + pagedTitles(36...40)
        XCTAssertEqual(recentTitles(viewModel), expected, "Docs 20 to 34 stay")
        XCTAssertEqual(cache.loadRecentDocuments()?.map { $0.title ?? "" }, expected)
        await viewModel.loadMoreRecent()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1)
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

    func testTheLastRowOfThePageDeletedOnTheServerIsNotKept() async {
        let firstPages = Counter()
        let cache = makeCache()
        stub(recents: { page in
            switch page {
            case 1:
                // Doc 20 was deleted elsewhere, so Doc 21 moves up to end the first page.
                return firstPages.next() == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(1...19) + [21], hasNext: true))
            default: return ok(documentPageFixture(Array(21...40), hasNext: true))
            }
        })
        let viewModel = makeOwnedViewModel(cache: cache)
        await viewModel.load()
        await viewModel.loadMoreRecent()

        await viewModel.load()
        await viewModel.load()  // and on every re-check after it

        let expected = pagedTitles(1...19) + pagedTitles(21...40)
        XCTAssertEqual(recentTitles(viewModel), expected)
        XCTAssertEqual(cache.loadRecentDocuments()?.map { $0.title ?? "" }, expected)
    }

    func testARowDeletedFromThePageOnTheServerIsNotKept() async {
        let firstPages = Counter()
        stub(recents: { page in
            switch page {
            case 1:
                // Doc 10 was deleted elsewhere, so Doc 21 moves up onto the first page.
                return firstPages.next() == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(1...9) + Array(11...21), hasNext: true))
            default: return ok(documentPageFixture(Array(21...40), hasNext: true))
            }
        })
        let viewModel = makeOwnedViewModel()
        await viewModel.load()
        await viewModel.loadMoreRecent()

        await viewModel.load()

        XCTAssertEqual(recentTitles(viewModel), pagedTitles(1...9) + pagedTitles(11...40))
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
        stub(
            recents: { _ in ok(empty) },
            search: { page in
                page == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(21...40), hasNext: true))
            })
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
    }
}

private func ok(_ body: Data) -> MockURLProtocol.Stub {
    .init(statusCode: 200, headers: [:], body: body, error: nil)
}
