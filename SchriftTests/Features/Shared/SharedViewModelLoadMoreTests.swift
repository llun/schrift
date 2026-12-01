import XCTest

@testable import Schrift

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
            if request.url?.path.contains("/accesses/") == true { return ok(Data("[]".utf8)) }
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

    func testTheAutomaticReCheckKeepsTheRowsBeyondThePageAndPullToRefreshDoesNot() async {
        let firstPages = Counter()
        stub { page in
            if page == 1 {
                return firstPages.next() == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture([77] + Array(1...19), hasNext: true))
            }
            return ok(documentPageFixture(Array(21...30), hasNext: false))
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()

        await viewModel.load()

        // Doc 20, pushed off the first page by Doc 77, is kept.
        XCTAssertEqual(titles(viewModel), ["Doc 77"] + pagedTitles(1...30))
        XCTAssertEqual(viewModel.loadMoreState, .hidden, "the cursor is kept: page 2 was the last")
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.count, 31)

        await viewModel.refresh()

        XCTAssertEqual(titles(viewModel), ["Doc 77"] + pagedTitles(1...19))
        XCTAssertEqual(viewModel.loadMoreState, .idle)
    }

    func testTheHeaderTotalGoesDownWhenARowIsDeletedHere() async {
        let defaults = makeDefaults("coordinator")
        let client = makeClient()
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults),
            replicaStore: ReplicaStore(
                directory: replicaDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        stub { _ in ok(documentPageFixture(Array(1...20), count: 42, hasNext: true)) }
        let viewModel = makeViewModel(coordinator: coordinator)
        await viewModel.load()

        coordinator.announceDocumentDeletedForTesting(pagedID(3))
        XCTAssertEqual(viewModel.documentCount, 41)
        // A deletion of a document this list does not hold leaves the total alone.
        coordinator.announceDocumentDeletedForTesting(pagedID(500))
        XCTAssertEqual(viewModel.documentCount, 41)
    }

    func testARowEditedFromALaterPageDoesNotTakeTheRowsBeforeItWithIt() async {
        let firstPages = Counter()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { page in
            switch page {
            case 1:
                return firstPages.next() == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture([35] + Array(1...19), hasNext: true))
            case 2: return ok(documentPageFixture(Array(21...40), hasNext: true))
            default: return ok(documentPageFixture(Array(41...42), hasNext: false))
            }
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()

        await viewModel.load()

        XCTAssertEqual(titles(viewModel), ["Doc 35"] + pagedTitles(1...34) + pagedTitles(36...40))
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.count, 40)
        await viewModel.loadMore()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=3"), 1)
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
    func testTheLastRowOfThePageDeletedOnTheServerIsNotKept() async {
        let firstPages = Counter()
        stub { page in
            switch page {
            case 1:
                return firstPages.next() == 1
                    ? ok(documentPageFixture(Array(1...20), hasNext: true))
                    : ok(documentPageFixture(Array(1...19) + [21], hasNext: true))
            default: return ok(documentPageFixture(Array(21...40), hasNext: true))
            }
        }
        let viewModel = makeViewModel()
        await viewModel.load()
        await viewModel.loadMore()

        await viewModel.load()

        XCTAssertEqual(titles(viewModel), pagedTitles(1...19) + pagedTitles(21...40))
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.count, 39)
    }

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

    func testWithoutAServerTotalTheHeaderCountsTheRowsLoaded() {
        cache.saveSharedWithMeDocuments(pagedDocuments(Array(1...3)))

        XCTAssertEqual(makeViewModel().documentCount, 3)
    }
}

private func ok(_ body: Data) -> MockURLProtocol.Stub {
    .init(statusCode: 200, headers: [:], body: body, error: nil)
}
