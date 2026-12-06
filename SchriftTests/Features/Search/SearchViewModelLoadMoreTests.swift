import XCTest

@testable import Schrift
@testable import SchriftCore

/// Loading the server's search results past their first page (`loadMore`). The on-device
/// matches are not paged.
@MainActor
final class SearchViewModelLoadMoreTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let me = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let suite = "SearchViewModelLoadMoreTests.\(UUID().uuidString)"
    private lazy var defaults = UserDefaults(suiteName: suite)!
    private lazy var directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        suite, isDirectory: true)
    private lazy var path = FakeNetworkPath(userDefaults: defaults)
    private lazy var signedIn: SignedInUserStore = {
        let store = SignedInUserStore(userDefaults: defaults)
        store.remember(me)
        return store
    }()

    // Async, so it runs on the main actor with the rest of the class.
    override func tearDown() async throws {
        MockURLProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func makeViewModel() -> SearchViewModel {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        return SearchViewModel(
            client: client, store: RecentSearchesStore(userDefaults: defaults), signedInUser: signedIn,
            availability: path.availability, listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            contentCache: DocumentContentCacheStore(directory: directory))
    }

    /// Answers the search by query and page. Records every request.
    private func stub(
        recorder: RequestRecorder = RequestRecorder(),
        _ answer: @escaping @Sendable (_ query: String, _ page: Int) -> MockURLProtocol.Stub
    ) {
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            let query =
                request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
                .queryItems?.first { $0.name == "q" }?.value ?? ""
            return answer(query, requestedPage(request) ?? 1)
        }
    }

    private func serverTitles(_ viewModel: SearchViewModel) -> [String] {
        viewModel.resultSet.server.map { $0.title ?? "" }
    }

    func testScrollingToTheEndAppendsEachPageWithPage2UntilTheServerHasNoNext() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _, page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                : ok(documentPageFixture(Array(21...33), hasNext: false))
        }
        let viewModel = makeViewModel()
        viewModel.query = "Road map"
        await viewModel.search()
        XCTAssertEqual(viewModel.loadMoreState, .idle)

        await viewModel.loadMore()

        XCTAssertEqual(serverTitles(viewModel), pagedTitles(1...33))
        XCTAssertEqual(viewModel.loadMoreState, .hidden)
        XCTAssertEqual(
            recorder.count(
                ofMethod: "GET", urlContaining: "docs.example.org/api/v1.0/documents/search/?q=Road%20map&page=2"), 1)
        let before = recorder.methods.count
        await viewModel.loadMore()
        XCTAssertEqual(recorder.methods.count, before, "nothing past the last page")
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "elsewhere.example"), 0)
    }

    func testAFailedPageKeepsTheRowsOffTheSearchErrorAndTryAgainLoadsIt() async {
        let attempts = Counter()
        stub { _, page in
            if page == 1 { return ok(documentPageFixture(Array(1...20), hasNext: true)) }
            return attempts.next() == 1
                ? .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                : ok(documentPageFixture(Array(21...22), hasNext: false))
        }
        let viewModel = makeViewModel()
        viewModel.query = "Road"
        await viewModel.search()

        await viewModel.loadMore()

        XCTAssertEqual(viewModel.loadMoreState, .failed)
        XCTAssertEqual(serverTitles(viewModel), pagedTitles(1...20))
        XCTAssertNil(viewModel.errorKey, "not the top-level search error")

        await viewModel.loadMore()

        XCTAssertEqual(serverTitles(viewModel), pagedTitles(1...22))
    }

    func testAPageThatLandsAfterANewQueryIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { query, page in
            if query == "Road map" { return ok(documentPageFixture(Array(101...120), hasNext: true)) }
            if page == 1 { return ok(documentPageFixture(Array(1...20), hasNext: true)) }
            return .init(
                statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel()
        viewModel.query = "Road"
        await viewModel.search()

        let late = Task { await viewModel.loadMore() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        viewModel.query = "Road map"
        await viewModel.search()
        gate.open()
        await late.value

        XCTAssertEqual(serverTitles(viewModel), pagedTitles(101...120))
        XCTAssertEqual(viewModel.loadMoreState, .idle, "the new query starts again from page 1")
    }

    func testOfflineLoadsNothing() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _, _ in ok(documentPageFixture(Array(1...20), hasNext: true)) }
        let viewModel = makeViewModel()
        viewModel.query = "Road"
        await viewModel.search()

        defaults.set(true, forKey: "schrift.workOffline")
        let before = recorder.methods.count
        await viewModel.loadMore()
        XCTAssertEqual(viewModel.loadMoreState, .hidden)

        defaults.set(false, forKey: "schrift.workOffline")
        path.setSatisfied(false)
        await waitUntil { viewModel.availability.isOffline }
        await viewModel.loadMore()

        XCTAssertEqual(recorder.methods.count, before)
        XCTAssertEqual(viewModel.loadMoreState, .hidden)
    }

    func testARowAPageRepeatsIsListedOnce() async {
        stub { _, page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                : ok(documentPageFixture(Array(19...25), hasNext: false))
        }
        let viewModel = makeViewModel()
        viewModel.query = "Road"
        await viewModel.search()

        await viewModel.loadMore()

        XCTAssertEqual(serverTitles(viewModel), pagedTitles(1...25))
    }

    func testTheSameQueryAgainWithALaterPageFailingLeavesTheRowsAsTheyWere() async {
        let server = PagedServer(Array(1...45))
        let failNextPage2 = Counter()
        stub { _, page in
            if page == 2, failNextPage2.current == 1 {
                _ = failNextPage2.next()
                return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
            }
            return server.page(page)
        }
        let viewModel = makeViewModel()
        viewModel.query = "Road"
        await viewModel.search()
        await viewModel.loadMore()
        server.edit(99)
        _ = failNextPage2.next()

        await viewModel.search()

        XCTAssertEqual(serverTitles(viewModel), pagedTitles(1...40), "not shrunk to the page that landed")
        XCTAssertEqual(viewModel.loadMoreState, .idle)
        XCTAssertNil(viewModel.errorKey)
    }

    func testSearchingTheSameQueryAgainFetchesEveryLoadedPageAndANewSessionDoesNot() async {
        let server = PagedServer(Array(1...45))
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _, page in server.page(page) }
        let viewModel = makeViewModel()
        viewModel.query = "Road"
        await viewModel.search()
        await viewModel.loadMore()
        server.edit(35)  // a later-page row edited to the top
        server.delete(20)  // and the last row of page 1 deleted

        await viewModel.search()  // Search reappearing: the same query, asked again

        XCTAssertEqual(serverTitles(viewModel), server.titles(pages: 2), "both pages, as the server has them now")
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 2)
        XCTAssertEqual(viewModel.loadMoreState, .idle)

        await viewModel.search(signInGeneration: 1)  // a re-login

        XCTAssertEqual(serverTitles(viewModel), server.titles(pages: 1))
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "page=2"), 2, "page 1 only")
        XCTAssertEqual(viewModel.loadMoreState, .idle)
    }

    func testATypoBackspacedInsideTheDebounceKeepsTheLoadedPagesAndTheEndRow() async {
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _, page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                : ok(documentPageFixture(Array(21...40), hasNext: true))
        }
        let viewModel = makeViewModel()
        viewModel.query = "report"
        await viewModel.search()
        await viewModel.loadMore()

        // "reports", backspaced before its request was sent: only "report" is asked again.
        viewModel.query = "reports"
        let typo = Task { await viewModel.search() }
        await waitUntil { viewModel.isSearching }
        viewModel.query = "report"
        await viewModel.search()
        await typo.value

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "q=reports"), 0)
        XCTAssertEqual(serverTitles(viewModel), pagedTitles(1...40))
        XCTAssertEqual(viewModel.loadMoreState, .idle)
    }

    func testAnAccountChangeDuringLoadMoreDropsThePage() async {
        let gate = MockURLProtocol.ResponseGate()
        let recorder = RequestRecorder()
        stub(recorder: recorder) { _, page in
            page == 1
                ? ok(documentPageFixture(Array(1...20), hasNext: true))
                : .init(
                    statusCode: 200, headers: [:], body: documentPageFixture(Array(21...40), hasNext: false),
                    error: nil, releasedBy: gate)
        }
        let viewModel = makeViewModel()
        viewModel.query = "Road"
        await viewModel.search()

        let late = Task { await viewModel.loadMore() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "page=2") == 1 }
        signedIn.remember(UUID())
        gate.open()
        await late.value

        signedIn.remember(me)
        XCTAssertEqual(serverTitles(viewModel), pagedTitles(1...20), "the other account's page is not appended")
    }
}

private func ok(_ body: Data) -> MockURLProtocol.Stub {
    .init(statusCode: 200, headers: [:], body: body, error: nil)
}
