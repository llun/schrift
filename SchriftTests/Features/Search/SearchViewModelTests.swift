import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class SearchViewModelTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!

    /// Every suite `makeStore` built, removed in tearDown so no plist outlives its test.
    private var suiteNames: [String] = []

    override func tearDown() {
        MockURLProtocol.reset()
        for name in suiteNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        suiteNames = []
        super.tearDown()
    }

    private func makeStore() -> RecentSearchesStore {
        let suiteName = "SearchViewModelTests.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let userDefaults = UserDefaults(suiteName: suiteName)!
        SignedInUserStore(userDefaults: userDefaults).remember(UUID())
        return RecentSearchesStore(userDefaults: userDefaults)
    }

    private func makeViewModel(store: RecentSearchesStore? = nil) -> SearchViewModel {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        return SearchViewModel(client: client, store: store ?? makeStore())
    }

    private static func paginatedFixture(id: String, title: String, isFavorite: Bool) -> Data {
        """
        {
            "count": 1,
            "next": null,
            "previous": null,
            "results": [
                {
                    "id": "\(id)",
                    "title": "\(title)",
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
                    "is_favorite": \(isFavorite)
                }
            ]
        }
        """.data(using: .utf8)!
    }

    func testLoadQuickAccessPopulatesFavorites() async {
        let viewModel = makeViewModel()
        let body = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Pinned Doc", isFavorite: true)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        await viewModel.loadQuickAccess()

        XCTAssertEqual(viewModel.quickAccess.map(\.title), ["Pinned Doc"])
    }

    func testSearchWithEmptyQueryClearsResults() async {
        let viewModel = makeViewModel()
        viewModel.results = []
        viewModel.query = "   "

        await viewModel.search()

        XCTAssertTrue(viewModel.results.isEmpty)
    }

    func testRecordSearchAddsRecentTerm() {
        let viewModel = makeViewModel()
        viewModel.query = "Roadmap"

        viewModel.recordSearch()

        XCTAssertEqual(viewModel.recentSearches.first, "Roadmap")
    }

    /// Quick access opens pages through the same row with no query typed: nothing is recorded.
    func testRecordSearchIgnoresABlankQuery() {
        let store = makeStore()
        let viewModel = makeViewModel(store: store)
        viewModel.query = "   "

        viewModel.recordSearch()

        XCTAssertTrue(viewModel.recentSearches.isEmpty)
        XCTAssertTrue(store.searches.isEmpty)
    }

    func testReturningToSearchRetainsQueryResultsAndRecentTerms() async {
        let viewModel = makeViewModel()
        let body = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Roadmap", isFavorite: true)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        viewModel.query = "Roadmap"
        viewModel.recordSearch()
        await viewModel.search()

        // The shell retains this same model when Search is popped or its tab is switched.
        await viewModel.loadQuickAccess()

        XCTAssertEqual(viewModel.query, "Roadmap")
        XCTAssertEqual(viewModel.results.map(\.title), ["Roadmap"])
        XCTAssertEqual(viewModel.recentSearches, ["Roadmap"])
        XCTAssertEqual(viewModel.quickAccess.map(\.title), ["Roadmap"])
    }

    func testNetworkLossWhileReturningKeepsResultsAndReportsSearchFailure() async {
        let viewModel = makeViewModel()
        viewModel.query = "Roadmap"
        let body = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Roadmap", isFavorite: true)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        await viewModel.search()
        viewModel.recordSearch()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        await viewModel.search()

        XCTAssertEqual(viewModel.errorKey, .search_error_search)
        XCTAssertFalse(viewModel.isSearching)
        XCTAssertEqual(viewModel.results.map(\.title), ["Roadmap"])
        XCTAssertEqual(viewModel.query, "Roadmap")
        XCTAssertEqual(viewModel.recentSearches, ["Roadmap"])
    }

    // MARK: - Rows for documents whose deletion is queued

    /// Search annotates too, so a document deleted from its own screen stops looking alive in
    /// results — and taps into the undo instead of opening.
    func testAResultIsAnnotatedOnceItsDeletionIsQueued() {
        let suiteName = "SearchViewModelTests.coordinator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let replicaDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchViewModelTests.\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: replicaDirectory)
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let user = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: ReplicaStore(
                directory: replicaDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(user)
        let viewModel = SearchViewModel(
            client: client, store: makeStore(), saveCoordinator: coordinator, signedInUser: signedIn)
        let document = searchDocument()
        XCTAssertFalse(viewModel.isDeletePending(document))

        coordinator.recordPendingDelete(documentID: document.id, ownerUserID: user)
        XCTAssertTrue(viewModel.isDeletePending(document))

        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.undoPendingDelete(document)
        XCTAssertFalse(viewModel.isDeletePending(document), "and the undo takes it off again")
        XCTAssertFalse(coordinator.isPendingDelete(documentID: document.id))
    }

    /// Without a coordinator — every `#Preview` — a row is never struck through, and the
    /// undo is a no-op that must not trap or issue a request.
    func testWithoutACoordinatorNoRowIsPendingDeleteAndUndoSendsNothing() {
        let viewModel = makeViewModel()
        let document = searchDocument()
        MockURLProtocol.stubHandler = { _ in
            XCTFail("undo without a coordinator must not hit the network")
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        XCTAssertFalse(viewModel.isDeletePending(document))
        viewModel.undoPendingDelete(document)

        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    // MARK: - search()

    func testSearchSendsTheTrimmedQueryAndInstallsResults() async {
        let viewModel = makeViewModel()
        let body = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Roadmap", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        viewModel.query = "  Road map \n"

        await viewModel.search()

        let url = MockURLProtocol.lastRequest?.url?.absoluteString ?? ""
        XCTAssertTrue(url.hasSuffix("documents/search/?q=Road%20map"), url)
        XCTAssertEqual(viewModel.results.map(\.title), ["Roadmap"])
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isSearching)
    }

    func testIsSearchingIsTrueWhileTheRequestIsInFlightAndFalseAfter() async {
        let viewModel = makeViewModel()
        let body = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Roadmap", isFavorite: false)
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: gate)
        }
        viewModel.query = "Roadmap"

        let task = Task { await viewModel.search() }
        await waitUntil { viewModel.isSearching }
        XCTAssertTrue(viewModel.results.isEmpty)

        gate.open()
        await task.value

        XCTAssertFalse(viewModel.isSearching)
        XCTAssertEqual(viewModel.results.map(\.title), ["Roadmap"])
    }

    func testAFailedSearchSetsTheSearchErrorAndClearsItOnTheNextSuccess() async {
        let viewModel = makeViewModel()
        viewModel.query = "Roadmap"
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.search()
        XCTAssertEqual(viewModel.errorKey, .search_error_search)
        XCTAssertFalse(viewModel.isSearching)
        XCTAssertTrue(viewModel.results.isEmpty)

        let body = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Roadmap", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        await viewModel.search()
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.results.map(\.title), ["Roadmap"])
    }

    /// Return after a failed search asks again — the failure left no rows to come back to —
    /// and still records the term.
    func testReturnAsksAgainAfterAFailedSearch() async {
        let viewModel = makeViewModel()
        viewModel.query = "Roadmap"
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.search()
        XCTAssertEqual(viewModel.errorKey, .search_error_search)

        let body = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Roadmap", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        await viewModel.submitSearch()

        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.results.map(\.title), ["Roadmap"])
        XCTAssertEqual(viewModel.recentSearches, ["Roadmap"])
    }

    /// Return without a failure only records the term: the rows on screen are the query's own.
    func testReturnWithoutAFailureSendsNothing() async {
        let viewModel = makeViewModel()
        viewModel.query = "Roadmap"

        await viewModel.submitSearch()

        XCTAssertNil(MockURLProtocol.lastRequest, "no request: there was no failure to repeat")

        // A refused delete is not the search's failure: searching again would only hide it.
        viewModel.errorKey = .options_error_delete
        await viewModel.submitSearch()
        XCTAssertNil(MockURLProtocol.lastRequest)
        XCTAssertEqual(viewModel.errorKey, .options_error_delete)
        XCTAssertEqual(viewModel.recentSearches, ["Roadmap"])
    }

    func testBlankQueryDoesNotHitTheNetworkAndEmptiesExistingResults() async {
        let viewModel = makeViewModel()
        let body = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Roadmap", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        viewModel.query = "Roadmap"
        await viewModel.search()
        XCTAssertFalse(viewModel.results.isEmpty)
        MockURLProtocol.lastRequest = nil
        MockURLProtocol.stubHandler = { _ in
            XCTFail("a blank query must not search")
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        viewModel.query = "  "
        await viewModel.search()

        XCTAssertTrue(viewModel.results.isEmpty)
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testAResultForADocumentDeletedSinceTheLoadIsFiltered() async {
        let suiteName = "SearchViewModelTests.filter.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let replicaDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SearchViewModelTests.\(UUID().uuidString)", isDirectory: true)
        defer {
            defaults.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: replicaDirectory)
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: ReplicaStore(
                directory: replicaDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let viewModel = SearchViewModel(
            client: client, store: makeStore(), saveCoordinator: coordinator,
            signedInUser: SignedInUserStore(userDefaults: defaults))
        let deletedID = "11111111-1111-4111-8111-111111111111"
        let body = Self.paginatedFixture(id: deletedID, title: "Gone", isFavorite: true)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        viewModel.query = "Gone"

        // A deletion announced before the search runs: the since-load filter must drop the row the
        // server still returns, from both the results and quick access.
        coordinator.announceDocumentDeletedForTesting(UUID(uuidString: deletedID)!)
        await viewModel.search()
        await viewModel.loadQuickAccess()

        XCTAssertTrue(viewModel.results.isEmpty)
        XCTAssertTrue(viewModel.quickAccess.isEmpty)

        // Restored from the trash, under the same id: it is found again.
        coordinator.documentWasRestored(UUID(uuidString: deletedID)!)
        await viewModel.search()
        await viewModel.loadQuickAccess()

        XCTAssertEqual(viewModel.results.count, 1)
        XCTAssertEqual(viewModel.quickAccess.count, 1)
    }

    // MARK: - loadQuickAccess / recents

    func testLoadQuickAccessFailureSetsTheQuickAccessError() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.loadQuickAccess()

        XCTAssertEqual(viewModel.errorKey, .search_error_quick)
        XCTAssertTrue(viewModel.quickAccess.isEmpty)
    }

    /// A failed load is not "no pinned documents": the section must read the error, not the
    /// empty hint.
    func testAFailedQuickAccessLoadReportsAnErrorRatherThanTheEmptyHint() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.loadQuickAccess()

        XCTAssertEqual(viewModel.quickAccessErrorKey, .search_error_quick)
        XCTAssertTrue(viewModel.quickAccess.isEmpty)
    }

    /// The error belongs to Quick access: a search typed meanwhile clears the shared message without
    /// reloading it, and only a successful reload takes it away.
    func testTheQuickAccessErrorOutlivesASearchAndGoesWithASuccessfulReload() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.loadQuickAccess()
        viewModel.errorKey = nil
        XCTAssertEqual(viewModel.quickAccessErrorKey, .search_error_quick)

        let body = #"{"count": 0, "next": null, "previous": null, "results": []}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        await viewModel.loadQuickAccess()
        XCTAssertNil(viewModel.quickAccessErrorKey)
    }

    /// Another sign-in starts from a clean slate: the previous session's failure is not shown for the
    /// new session's Quick access before it has loaded.
    func testANewSessionDoesNotInheritTheQuickAccessError() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.loadQuickAccess()
        XCTAssertEqual(viewModel.quickAccessErrorKey, .search_error_quick)

        viewModel.beginSession(signInGeneration: 2)

        XCTAssertNil(viewModel.quickAccessErrorKey)
    }

    func testAnEmptyQuickAccessLoadShowsTheEmptyHint() async {
        let viewModel = makeViewModel()
        let body = #"{"count": 0, "next": null, "previous": null, "results": []}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        await viewModel.loadQuickAccess()

        XCTAssertNil(viewModel.quickAccessErrorKey)
    }

    func testClearRecentEmptiesTheModelAndTheStore() {
        let store = makeStore()
        let viewModel = makeViewModel(store: store)
        viewModel.query = "Roadmap"
        viewModel.recordSearch()
        XCTAssertEqual(viewModel.recentSearches, ["Roadmap"])

        viewModel.clearRecent()

        XCTAssertTrue(viewModel.recentSearches.isEmpty)
        XCTAssertTrue(store.searches.isEmpty)
    }

    /// Search's Clear removes the signed-in account's searches, never another account's.
    func testClearRecentLeavesAnotherAccountsList() {
        let defaults = UserDefaults(suiteName: "SearchViewModelTests.clear.\(UUID().uuidString)")!
        let signedIn = SignedInUserStore(userDefaults: defaults)
        let store = RecentSearchesStore(userDefaults: defaults)
        let other = UUID()
        signedIn.remember(other)
        store.add("Budget")
        signedIn.remember(UUID())
        let viewModel = makeViewModel(store: store)
        viewModel.query = "Roadmap"
        viewModel.recordSearch()

        viewModel.clearRecent()

        XCTAssertTrue(viewModel.recentSearches.isEmpty)
        signedIn.remember(other)
        XCTAssertEqual(store.searches, ["Budget"], "another account's list stays")
    }

    func testSelectRecentSetsTheQuery() {
        let viewModel = makeViewModel()
        viewModel.selectRecent("Roadmap")
        XCTAssertEqual(viewModel.query, "Roadmap")
    }

    private func searchDocument() -> Document {
        Document(
            id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!, title: "Doomed",
            excerpt: nil, abilities: DocumentAbilities(), linkReach: .restricted, linkRole: .reader,
            isFavorite: false, depth: 1, numchild: 0, path: "0001",
            createdAt: Date(), updatedAt: Date(), userRole: nil, creator: nil)
    }

    /// An account change clears the stored searches from another instance; the screen's next
    /// session shows that, not the previous account's list.
    func testANewSessionRereadsRecentSearches() {
        let suiteName = "SearchViewModelTests.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        defer { userDefaults.removePersistentDomain(forName: suiteName) }
        SignedInUserStore(userDefaults: userDefaults).remember(UUID())
        RecentSearchesStore(userDefaults: userDefaults).add("Roadmap")
        let viewModel = makeViewModel(store: RecentSearchesStore(userDefaults: userDefaults))
        XCTAssertEqual(viewModel.recentSearches, ["Roadmap"])

        RecentSearchesStore(userDefaults: userDefaults).clear()
        viewModel.beginSession(signInGeneration: 1)

        XCTAssertTrue(viewModel.recentSearches.isEmpty)
    }

    /// The account id learned after the session began makes its list readable again.
    func testRecentSearchesReloadOnceTheAccountIsKnown() {
        let suiteName = "SearchViewModelTests.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        defer { userDefaults.removePersistentDomain(forName: suiteName) }
        let signedInUser = SignedInUserStore(userDefaults: userDefaults)
        let account = UUID()
        signedInUser.remember(account)
        RecentSearchesStore(userDefaults: userDefaults).add("Roadmap")
        signedInUser.clear()
        let viewModel = makeViewModel(store: RecentSearchesStore(userDefaults: userDefaults))
        XCTAssertEqual(viewModel.recentSearches, [])

        signedInUser.remember(account)
        viewModel.reloadRecentSearches()

        XCTAssertEqual(viewModel.recentSearches, ["Roadmap"])
    }

    /// Production builds Search's three caches itself, each bound to its client's server.
    func testTheDefaultCachesAreBoundToTheClientsServer() throws {
        let client = DocsAPIClient(
            baseURL: try XCTUnwrap(URL(string: "https://other.example.org/api/v1.0/")),
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })

        let viewModel = SearchViewModel(client: client, store: makeStore())

        XCTAssertEqual(viewModel.listCache.serverOrigin, "https://other.example.org")
        XCTAssertEqual(viewModel.childrenCache.serverOrigin, "https://other.example.org")
        XCTAssertEqual(viewModel.contentCache.serverOrigin, "https://other.example.org")
    }

    func testLoadQuickAccessFetchesAll45PinnedDocumentsAcrossPages() async {
        let viewModel = makeViewModel()
        let pages: [Int: Data] = [
            1: documentPageFixture(Array(1...20), count: 45, hasNext: true, favorites: Set(1...20)),
            2: documentPageFixture(Array(21...40), count: 45, hasNext: true, favorites: Set(21...40)),
            3: documentPageFixture(Array(41...45), count: 45, hasNext: false, favorites: Set(41...45)),
        ]
        MockURLProtocol.stubHandler = { request in
            if request.url?.path.hasSuffix("/config") == true {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"5.7.0"}"#.utf8), error: nil)
            }
            let page = requestedPage(request) ?? 1
            return .init(statusCode: 200, headers: [:], body: pages[page] ?? Data(), error: nil)
        }

        await viewModel.loadQuickAccess()

        XCTAssertEqual(viewModel.quickAccess.map(\.title), pagedTitles(1...45))
        XCTAssertNil(viewModel.errorKey)
    }

    func testLoadQuickAccessFailureOnPage2KeepsOldRows() async {
        let viewModel = makeViewModel()
        let initial = documentPageFixture([1, 2], count: 2, hasNext: false, favorites: [1, 2])
        MockURLProtocol.stubHandler = { request in
            if request.url?.path.hasSuffix("/config") == true {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"5.7.0"}"#.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: initial, error: nil)
        }
        await viewModel.loadQuickAccess()
        XCTAssertEqual(viewModel.quickAccess.map(\.title), ["Doc 1", "Doc 2"], "precondition")

        let page1 = documentPageFixture(Array(1...20), count: 45, hasNext: true, favorites: Set(1...20))
        MockURLProtocol.stubHandler = { request in
            if requestedPage(request) == nil {
                return .init(statusCode: 200, headers: [:], body: page1, error: nil)
            }
            return .init(statusCode: 503, headers: [:], body: Data(), error: nil)
        }

        await viewModel.loadQuickAccess()

        XCTAssertEqual(viewModel.quickAccess.map(\.title), ["Doc 1", "Doc 2"], "keeps previous rows")
        XCTAssertEqual(viewModel.errorKey, .search_error_quick)
    }
}
