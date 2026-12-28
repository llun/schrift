import Observation
import XCTest

@testable import Schrift
@testable import SchriftCore

/// Loading Shared past its first page (`loadMore`), and the header's server total.
@MainActor
final class SharedViewModelLoadMoreTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let owner = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private var suiteNames: [String] = []
    private lazy var preferences = makeDefaults("preferences")
    private lazy var cache = DocumentCacheStore(userDefaults: makeDefaults("cache"))
    private let replicaDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("SharedViewModelLoadMoreTests.\(UUID().uuidString)", isDirectory: true)

    // Async, so it runs on the main actor with the rest of the class.
    override func tearDown() async throws {
        MockURLProtocol.reset()
        for name in suiteNames { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        try? FileManager.default.removeItem(at: replicaDirectory)
        try await super.tearDown()
    }

    private func makeDefaults(_ label: String) -> UserDefaults {
        let name = "SharedViewModelLoadMoreTests.\(label).\(UUID().uuidString)"
        suiteNames.append(name)
        return UserDefaults(suiteName: name)!
    }

    private func makeClient() -> DocsAPIClient {
        DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
    }

    private func makeSignedInUser(_ userID: UUID?) -> SignedInUserStore {
        let store = SignedInUserStore(userDefaults: makeDefaults("signedIn"))
        store.remember(userID)
        return store
    }

    /// The account the view models here are signed in as unless a test says otherwise; a next
    /// page is only loaded for rows fetched for it.
    private lazy var signedIn = makeSignedInUser(owner)

    private func makeViewModel(
        availability: OnlineAvailability? = nil, coordinator: DocumentSaveCoordinator? = nil,
        signedInUser: SignedInUserStore? = nil
    ) -> SharedViewModel {
        SharedViewModel(
            client: makeClient(), cache: cache, userDefaults: preferences, saveCoordinator: coordinator,
            signedInUser: signedInUser ?? signedIn, availability: availability)
    }

    /// Answers the list by page from `pages` and each row's accesses with none. Records every request.
    private func stub(
        recorder: RequestRecorder = RequestRecorder(),
        _ pages: @escaping @Sendable (Int) -> MockURLProtocol.Stub
    ) {
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            // `URL.path` drops the trailing slash.
            if request.url?.path.hasSuffix("/accesses") == true { return ok(Data("[]".utf8)) }
            return pages(requestedPage(request) ?? 1)
        }
    }

    private func titles(_ viewModel: SharedViewModel) -> [String] {
        viewModel.documents.map { $0.title ?? "" }
    }

    func testScrollingToTheEndAppendsEachPageUntilTheServerHasNoNextAndTheHeaderCountsTheServerTotal() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            switch page {
            case 1: ok(documentPageFixture(Array(1...20), count: 30, hasNext: true))
            default: ok(documentPageFixture(Array(21...30), count: 30, hasNext: false))
            }
        }
        let viewModel = makeViewModel()

        await viewModel.load()
        XCTAssertEqual(viewModel.documentCount, 30, "the server's total, not the 20 rows loaded")
        XCTAssertEqual(viewModel.loadMoreState, .idle)

        await viewModel.loadMore()

        XCTAssertEqual(titles(viewModel), pagedTitles(1...30))
        XCTAssertEqual(viewModel.loadMoreState, .hidden)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "ordering="), 0)
        let lists = recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=false")
        await viewModel.loadMore()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=false"), lists)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "elsewhere.example"), 0)
        // Only the new rows are enriched: one `/accesses/` per row, 30 in all.
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "/accesses/") == 30 }
    }

    func testAFailedPageKeepsTheRowsAndTryAgainLoadsIt() async {
        let attempts = Counter()
        stub { page in
            if page == 1 { return ok(documentPageFixture(Array(1...20), count: 25, hasNext: true)) }
            return attempts.next() == 1
                ? .init(statusCode: 503, headers: [:], body: Data(), error: nil)
                : ok(documentPageFixture(Array(21...25), count: 25, hasNext: false))
        }
        let viewModel = makeViewModel()
        await viewModel.load()

        await viewModel.loadMore()

        XCTAssertEqual(viewModel.loadMoreState, .failed)
        XCTAssertEqual(titles(viewModel), pagedTitles(1...20))
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isOffline)

        await viewModel.loadMore()

        XCTAssertEqual(titles(viewModel), pagedTitles(1...25))
    }

    func testAPageThatLandsAfterAPullToRefreshIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let firstPages = Counter()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            if page == 1 {
                return firstPages.next() == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(101...120), hasNext: true))
            }
            return .init(
                statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel()
        await viewModel.load()

        let late = Task { await viewModel.loadMore() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        await viewModel.refresh()
        gate.open()
        await late.value

        XCTAssertEqual(titles(viewModel), pagedTitles(101...120))
        XCTAssertEqual(viewModel.loadMoreState, .idle)
    }

    func testOfflineShowsEveryCachedPageAndTheCachedTotalAndLoadsNothing() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), count: 57, hasNext: true))
                : ok(documentPageFixture(Array(21...40), count: 57, hasNext: true))
        }
        let path = FakeNetworkPath(userDefaults: preferences)
        let viewModel = makeViewModel(availability: path.availability)
        await viewModel.load()
        await viewModel.loadMore()

        // A relaunch with Work Offline on: every page from the cache, with the server's total.
        preferences.set(true, forKey: "schrift.workOffline")
        let relaunched = makeViewModel(availability: path.availability)
        await relaunched.load()
        let before = recorder.methods.count
        await relaunched.loadMore()

        XCTAssertEqual(titles(relaunched), pagedTitles(1...40))
        XCTAssertEqual(relaunched.documentCount, 57)
        XCTAssertEqual(relaunched.loadMoreState, .hidden)
        XCTAssertEqual(recorder.methods.count, before)

        // And the path down, with Work Offline off, loads nothing on the online screen either.
        preferences.set(false, forKey: "schrift.workOffline")
        path.setSatisfied(false)
        await waitUntil { viewModel.isOffline }
        await viewModel.loadMore()
        XCTAssertEqual(recorder.methods.count, before)
        XCTAssertEqual(viewModel.loadMoreState, .hidden)
    }

    func testARowAPageRepeatsIsListedOnce() async {
        stub { page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                : ok(documentPageFixture(Array(20...24), hasNext: false))
        }
        let viewModel = makeViewModel()
        await viewModel.load()

        await viewModel.loadMore()

        XCTAssertEqual(titles(viewModel), pagedTitles(1...24))
    }

    /// A coordinator of its own, for announcing a landed deletion.
    private func makeCoordinator() -> DocumentSaveCoordinator {
        let defaults = makeDefaults("coordinator")
        return DocumentSaveCoordinator(
            client: makeClient(), draftStore: PendingDraftStore(userDefaults: defaults),
            replicaStore: ReplicaStore(
                directory: replicaDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
    }

    func testTheHeaderTotalGoesDownWhenARowIsDeletedHere() async {
        let coordinator = makeCoordinator()
        stub { _ in ok(documentPageFixture(Array(1...20), count: 42, hasNext: true)) }
        let viewModel = makeViewModel(coordinator: coordinator)
        await viewModel.load()

        coordinator.announceDocumentDeletedForTesting(pagedID(3))
        XCTAssertEqual(viewModel.documentCount, 41)
        // A deletion of a document this list does not hold leaves the total alone.
        coordinator.announceDocumentDeletedForTesting(pagedID(500))
        XCTAssertEqual(viewModel.documentCount, 41)
    }

    func testARestoredRowIsListedAndCountedAgain() async {
        let coordinator = makeCoordinator()
        stub { _ in ok(documentPageFixture(Array(1...20), count: 42, hasNext: true)) }
        let viewModel = makeViewModel(coordinator: coordinator)
        await viewModel.load()
        coordinator.announceDocumentDeletedForTesting(pagedID(3))

        coordinator.documentWasRestored(pagedID(3))
        await viewModel.load()

        XCTAssertEqual(titles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(viewModel.documentCount, 42)
    }

    /// A page in flight was counted by the server before a deletion made here landed: its total
    /// must not count the deleted row again.
    func testADeletionWhileAPageIsInFlightStaysOffTheTotal() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), count: 42, hasNext: true))
                : .init(
                    statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), count: 42, hasNext: true),
                    error: nil, releasedBy: gate)
        }
        let coordinator = makeCoordinator()
        let viewModel = makeViewModel(coordinator: coordinator)
        await viewModel.load()

        let late = Task { await viewModel.loadMore() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        coordinator.announceDocumentDeletedForTesting(pagedID(3))
        XCTAssertEqual(viewModel.documentCount, 41)
        gate.open()
        await late.value

        XCTAssertEqual(viewModel.documentCount, 41, "the page's count predates the deletion")
        XCTAssertEqual(cache.loadSharedWithMeTotalCount(), 41)
        XCTAssertEqual(titles(viewModel).count, 39)
    }

    func testADeletionWhileTheReCheckIsInFlightStaysOffTheTotal() async {
        let gate = MockURLProtocol.ResponseGate()
        let holdFirstPage = Counter()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            let rows = page == 1 ? Array(1...20) : Array(21...40)
            let body = documentPageFixture(rows, count: 42, hasNext: true)
            guard page == 1, holdFirstPage.current == 1 else { return ok(body) }
            return .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: gate)
        }
        let coordinator = makeCoordinator()
        let viewModel = makeViewModel(coordinator: coordinator)
        await viewModel.load()
        await viewModel.loadMore()
        _ = holdFirstPage.next()

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=false") == 3 }
        // Doc 3 on the held page, Doc 25 on the page the re-check asks next: both counted at 42.
        coordinator.announceDocumentDeletedForTesting(pagedID(3))
        coordinator.announceDocumentDeletedForTesting(pagedID(25))
        gate.open()
        await reCheck.value

        XCTAssertEqual(viewModel.documentCount, 40)
        XCTAssertEqual(titles(viewModel).count, 38)
    }

    func testAnotherAccountsReCheckStartsAgainFromThePage() async {
        cache.saveSharedWithMeDocuments(pagedDocuments(Array(1...25)), fetchedFor: UUID())
        stub { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) }
        let viewModel = makeViewModel()

        await viewModel.load()

        XCTAssertEqual(titles(viewModel), pagedTitles(1...20), "another account's rows past page 1 go")
    }

    func testLoadMoreForAnotherAccountsRowsRequestsNothing() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) }
        let viewModel = makeViewModel()
        await viewModel.load()

        signedIn.remember(UUID())  // the re-login sheet answered by someone else
        await viewModel.loadMore()

        XCTAssertEqual(viewModel.loadMoreState, .hidden)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 0)
    }

    /// After a cookie handover whose `/users/me/` failed the account is unknown, and so is the
    /// rows' owner: the list still pages (this screen's refresh does not re-learn the id).
    func testWithTheAccountUnknownTheEndRowStillLoads() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                : ok(documentPageFixture(Array(21...40), hasNext: false))
        }
        let viewModel = makeViewModel(signedInUser: makeSignedInUser(nil))
        await viewModel.load()
        XCTAssertEqual(viewModel.loadMoreState, .idle)

        await viewModel.loadMore()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1)
        XCTAssertEqual(titles(viewModel), pagedTitles(1...40))
        XCTAssertNil(cache.sharedWithMeDocumentsOwner(), "cached as nobody's, as the first page was")
    }

    /// Rows loaded while the account was unknown belong only to that sign-in: a re-login clears
    /// the identity (moving its epoch) and may be anyone, even before its id is learned.
    func testAnUnknownAccountsRowsFromAnEarlierSignInRequestNothing() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) }
        let unknown = makeSignedInUser(nil)
        let viewModel = makeViewModel(signedInUser: unknown)
        await viewModel.load()

        unknown.clear()  // a re-login whose `/users/me/` failed too
        await viewModel.loadMore()

        XCTAssertEqual(viewModel.loadMoreState, .hidden)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 0)
    }

    func testAPageInFlightAcrossAReLoginWithTheAccountUnknownIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                : .init(
                    statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                    error: nil, releasedBy: gate)
        }
        let unknown = makeSignedInUser(nil)
        let viewModel = makeViewModel(signedInUser: unknown)
        await viewModel.load()

        let late = Task { await viewModel.loadMore() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        unknown.clear()
        gate.open()
        await late.value

        XCTAssertEqual(titles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.count, 20, "nor cached")
    }

    func testAKnownAccountsRowsWithTheAccountNowUnknownRequestNothing() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _ in ok(documentPageFixture(Array(1...20), hasNext: true)) }
        let viewModel = makeViewModel()
        await viewModel.load()

        signedIn.clear()  // a sign-out or a re-login under way
        await viewModel.loadMore()

        XCTAssertEqual(viewModel.loadMoreState, .hidden)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 0)
    }

    /// A list with no second page to fetch checks the account too.
    func testAnAccountChangeDuringTheFirstPageDropsIt() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _ in
            .init(
                statusCode: 200, headers: [:], body: documentPageFixture([1, 2], hasNext: false), error: nil,
                releasedBy: gate)
        }
        let viewModel = makeViewModel()

        let late = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "/documents/") == 1 }
        signedIn.clear()
        signedIn.remember(UUID())
        gate.open()
        await late.value

        XCTAssertEqual(titles(viewModel), [])
        XCTAssertNil(cache.loadSharedWithMeDocuments(), "nor cached")
        XCTAssertFalse(viewModel.isLoading)
    }

    func testAnAccountChangeDuringLoadMoreDropsThePage() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                : .init(
                    statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                    error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel()
        await viewModel.load()

        let late = Task { await viewModel.loadMore() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        signedIn.remember(UUID())
        gate.open()
        await late.value

        XCTAssertEqual(titles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.count, 20, "nor cached")
    }

    // MARK: - The automatic re-check

    /// Loads `pages` pages of `server`, applies `edit` on the server, and re-checks: the list must
    /// be exactly what the server's first `pages` pages say now, one request per page.
    private func assertReCheck(
        pages: Int = 2, _ edit: (PagedServer) -> Void, file: StaticString = #filePath, line: UInt = #line
    ) async {
        MockURLProtocol.reset()
        cache = DocumentCacheStore(userDefaults: makeDefaults("cache"))  // each scenario starts uncached
        let server = PagedServer(Array(1...45))
        let recorder = RequestRecorder()
        stub(recorder: recorder) { server.page($0) }
        let viewModel = makeViewModel()
        await viewModel.load()
        for _ in 1..<pages { await viewModel.loadMore() }
        edit(server)
        let lastPageAsks = recorder.count(ofMethod: "GET", urlContaining: "page=\(pages)")

        await viewModel.load()

        XCTAssertEqual(titles(viewModel), server.titles(pages: pages), file: file, line: line)
        XCTAssertEqual(
            cache.loadSharedWithMeDocuments()?.map { $0.title ?? "" }, server.titles(pages: pages), file: file,
            line: line)
        XCTAssertEqual(
            recorder.count(ofMethod: "GET", urlContaining: "page=\(pages)"), lastPageAsks + 1, file: file, line: line)
    }

    func testTheReCheckShowsEveryLoadedPageAsTheServerNowPagesIt() async {
        await assertReCheck { $0.edit(99) }
        await assertReCheck { $0.edit(35) }
        await assertReCheck { $0.delete(20) }
        await assertReCheck { server in
            server.edit(38)
            for number in 1...19 { server.edit(number) }
        }
    }

    func testAFailedLaterPageLeavesTheListAsItWas() async {
        let server = PagedServer(Array(1...45))
        let failNextPage2 = Counter()
        stub { page in
            if page == 2, failNextPage2.current == 1 {
                _ = failNextPage2.next()
                return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
            }
            return server.page(page)
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()
        server.edit(99)
        _ = failNextPage2.next()

        await viewModel.load()

        XCTAssertEqual(titles(viewModel), pagedTitles(1...40), "not shrunk to the page that landed")
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.map { $0.title ?? "" }, pagedTitles(1...40))
        XCTAssertEqual(viewModel.loadMoreState, .idle)
        XCTAssertNil(viewModel.errorKey)
    }

    /// A pull to refresh that fails lands while the re-check's last page is still in flight: the
    /// re-check is superseded after its pages landed and must still give the cursor back.
    func testAPullThatFailsDuringAReCheckFreesTheEndRow() async {
        let server = PagedServer(Array(1...45))
        let gate = MockURLProtocol.ResponseGate()
        let page1Asks = Counter()
        let page2Asks = Counter()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            if page == 1, page1Asks.next() == 3 {
                return .init(statusCode: 500, headers: [:], body: Data(), error: nil)  // the pull
            }
            let answer = server.page(page)
            guard page == 2, page2Asks.next() == 2 else { return answer }
            return .init(statusCode: 200, headers: [:], body: answer.body, error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        await viewModel.refresh()  // fails
        gate.open()
        await reCheck.value

        XCTAssertEqual(titles(viewModel), pagedTitles(1...40))
        XCTAssertEqual(viewModel.loadMoreState, .idle, "not stuck on the placeholder rows")
        await viewModel.loadMore()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1, "the next scroll loads")
    }

    /// "Couldn't load more" survives a re-check that was cut short: the end row is as it was.
    func testACutShortReCheckKeepsCouldNotLoadMore() async {
        let server = PagedServer(Array(1...45))
        let page2Asks = Counter()
        stub { page in
            if page == 3 || (page == 2 && page2Asks.next() == 2) {
                return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
            }
            return server.page(page)
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()
        await viewModel.loadMore()
        XCTAssertEqual(viewModel.loadMoreState, .failed)

        await viewModel.load()  // its page 2 fails

        XCTAssertEqual(viewModel.loadMoreState, .failed)
    }

    /// The passive re-check runs in the screen's `.task(id:)`, which a tab switch cancels mid-way.
    func testACancelledReCheckLeavesTheListAsItWas() async {
        let server = PagedServer(Array(1...45))
        let gate = MockURLProtocol.ResponseGate()
        let holdPage2 = Counter()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            guard page == 2, holdPage2.current == 1 else { return server.page(page) }
            let answer = server.page(2)
            return .init(statusCode: answer.statusCode, headers: [:], body: answer.body, error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()
        server.edit(99)
        _ = holdPage2.next()

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        reCheck.cancel()
        gate.open()
        await reCheck.value

        XCTAssertEqual(titles(viewModel), pagedTitles(1...40))
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.map { $0.title ?? "" }, pagedTitles(1...40))
        XCTAssertEqual(viewModel.loadMoreState, .idle)
    }

    /// One `/accesses/` GET per row: a re-check of every loaded page enriches the first page and
    /// any row with nothing yet, not every row again.
    func testAReCheckEnrichesTheFirstPageAndRowsWithNothingYet() async {
        let server = PagedServer(Array(1...45))
        let recorder = RequestRecorder()
        stub(recorder: recorder) { server.page($0) }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()
        let asked = recorder.count(ofMethod: "GET", urlContaining: "/accesses/")
        XCTAssertEqual(asked, 40)

        await viewModel.load()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "/accesses/"), asked + 20)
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
        stub(recorder: recorder) { page in
            let answer = server.page(page)
            if page == 3, page3Asks.next() == 1 {
                return .init(statusCode: 200, headers: [:], body: answer.body, error: nil, releasedBy: holdPage3)
            }
            if page == 2, page2Asks.next() == 2 {
                return .init(statusCode: 200, headers: [:], body: answer.body, error: nil, releasedBy: holdPage2)
            }
            return answer
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()
        let loadMore = Task { await viewModel.loadMore() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=3") == 1 }

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        holdPage3.open()
        await loadMore.value
        XCTAssertEqual(titles(viewModel), pagedTitles(1...40), "not appended")
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.count, 40, "nor cached")
        holdPage2.open()
        await reCheck.value

        XCTAssertEqual(titles(viewModel), pagedTitles(1...40))
        XCTAssertEqual(viewModel.loadMoreState, .idle)
    }

    func testAReCheckCutOffByAPullToRefreshDropsTheRest() async {
        let server = PagedServer(Array(1...45))
        let gate = MockURLProtocol.ResponseGate()
        let holdPage2 = Counter()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            guard page == 2, holdPage2.current == 1 else { return server.page(page) }
            let answer = server.page(2)
            return .init(statusCode: answer.statusCode, headers: [:], body: answer.body, error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()
        await viewModel.loadMore()
        _ = holdPage2.next()

        let reCheck = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 2 }
        await viewModel.refresh()
        gate.open()
        await reCheck.value

        XCTAssertEqual(titles(viewModel), pagedTitles(1...20))
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1, "the re-check went no further")
    }

    /// Unknown-account rows re-seeded from the cache after a re-login (Work Offline here) stay that
    /// earlier sign-in's: back online, nothing pages from them.
    func testAnUnstampedCacheReSeededAfterAReLoginOwnsNothing() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            ok(documentPageFixture(Array((page - 1) * 20 + 1...page * 20), hasNext: true))
        }
        let unknown = makeSignedInUser(nil)
        let viewModel = makeViewModel(signedInUser: unknown)
        await viewModel.load()
        unknown.clear()  // the re-login sheet answered by someone whose id is not learned either

        preferences.set(true, forKey: "schrift.workOffline")
        await viewModel.load()  // re-seeds from the cache
        preferences.set(false, forKey: "schrift.workOffline")
        await viewModel.loadMore()

        XCTAssertEqual(viewModel.loadMoreState, .hidden)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 0)
    }

    func testAnUnknownAccountsRowsStillPageOnceTheIdIsLearnedInTheSameSignIn() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            ok(documentPageFixture(Array((page - 1) * 20 + 1...page * 20), hasNext: true))
        }
        let unknown = makeSignedInUser(nil)
        let viewModel = makeViewModel(signedInUser: unknown)
        await viewModel.load()

        unknown.remember(owner)  // `/users/me/` answers later, in the same sign-in
        await viewModel.loadMore()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 1)
        XCTAssertEqual(titles(viewModel), pagedTitles(1...40))
    }

    /// Shared is built inside a view's body (`MainTabView`); see Home's twin of this test.
    func testBuildingItFromTheCacheReadsNoRowsItWrites() {
        for owner in [owner, nil] as [UUID?] {
            cache = DocumentCacheStore(userDefaults: makeDefaults("cache"))
            cache.saveSharedWithMeDocuments(pagedDocuments(Array(1...20)), fetchedFor: owner)
            let changes = Counter()
            var built: SharedViewModel?
            withObservationTracking {
                built = makeViewModel()
            } onChange: {
                _ = changes.next()
            }
            // A row change the body would see only if building it had read the rows.
            built?.documents = []
            XCTAssertEqual(changes.current, 0, "owner \(String(describing: owner))")
        }
    }

    func testWithoutAServerTotalTheHeaderCountsTheRowsLoaded() {
        cache.saveSharedWithMeDocuments(pagedDocuments(Array(1...3)))

        XCTAssertEqual(makeViewModel().documentCount, 3)
    }
}

private func ok(_ body: Data) -> MockURLProtocol.Stub {
    .init(statusCode: 200, headers: [:], body: body, error: nil)
}
