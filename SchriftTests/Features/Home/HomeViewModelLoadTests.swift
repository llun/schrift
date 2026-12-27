import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class HomeViewModelLoadTests: HomeViewModelTestCase {
    func testLoadPopulatesPinnedAndRecentDocuments() async {
        let viewModel = makeViewModel()
        let pinnedBody = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Pinned Doc", isFavorite: true)
        let recentBody = Self.paginatedFixture(
            id: "22222222-2222-4222-8222-222222222222", title: "Recent Doc", isFavorite: false)
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            if path.contains("favorite_list") {
                return .init(statusCode: 200, headers: [:], body: pinnedBody, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: recentBody, error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.pinnedDocuments.map(\.title), ["Pinned Doc"])
        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["Recent Doc"])
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertNil(viewModel.errorKey)
    }

    func testLoadOrdersPinnedDocumentsNewestFirstWhateverTheServerOrder() async {
        let viewModel = makeViewModel()
        let older = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let newer = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        // The favorites action's own order is unspecified; serve it oldest-first with distinct
        // updated_at values so only `stablePinnedOrder` can put the newer document on top.
        let pinnedBody = Data(
            """
            {
                "count": 2, "next": null, "previous": null,
                "results": [
                    {
                        "id": "\(older.uuidString.lowercased())", "title": "Older", "excerpt": null,
                        "abilities": {}, "computed_link_reach": "restricted", "computed_link_role": null,
                        "created_at": "2026-01-01T00:00:00Z", "creator": null, "depth": 1,
                        "link_role": "reader", "link_reach": "restricted", "numchild": 0, "path": "0001",
                        "updated_at": "2026-01-01T00:00:00Z", "user_role": "owner", "is_favorite": true
                    },
                    {
                        "id": "\(newer.uuidString.lowercased())", "title": "Newer", "excerpt": null,
                        "abilities": {}, "computed_link_reach": "restricted", "computed_link_role": null,
                        "created_at": "2026-01-01T00:00:00Z", "creator": null, "depth": 1,
                        "link_role": "reader", "link_reach": "restricted", "numchild": 0, "path": "0002",
                        "updated_at": "2026-03-01T00:00:00Z", "user_role": "owner", "is_favorite": true
                    }
                ]
            }
            """.utf8)
        let recentBody = Self.paginatedFixture(
            id: "33333333-3333-4333-8333-333333333333", title: "Recent Doc", isFavorite: false)
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            if path.contains("favorite_list") {
                return .init(statusCode: 200, headers: [:], body: pinnedBody, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: recentBody, error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.pinnedDocuments.map(\.id), [newer, older])
    }

    func testLoadOnNewServerDoesNotLoseRecentsToRemovedFavoritesRoute() async {
        let viewModel = makeViewModel()
        let log = RequestRecorder()
        let pinnedBody = Self.paginatedFixture(
            id: "11111111-1111-4111-8111-111111111111", title: "Pinned Doc", isFavorite: true)
        let recentBody = Self.paginatedFixture(
            id: "22222222-2222-4222-8222-222222222222", title: "Recent Doc", isFavorite: false)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            switch request.url?.absoluteString {
            case "https://docs.example.org/api/v1.0/config/":
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"5.7.0"}"#.utf8), error: nil)
            case "https://docs.example.org/api/v1.0/documents/favorite_list/?page_size=200":
                return .init(statusCode: 404, headers: [:], body: Data(#"{"detail":"Not found."}"#.utf8), error: nil)
            case "https://docs.example.org/api/v1.0/documents/favorites/?page_size=200":
                return .init(statusCode: 200, headers: [:], body: pinnedBody, error: nil)
            default:
                return .init(statusCode: 200, headers: [:], body: recentBody, error: nil)
            }
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.pinnedDocuments.map(\.title), ["Pinned Doc"])
        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["Recent Doc"])
        XCTAssertFalse(viewModel.isOffline)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/documents/favorite_list/"), 0)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/documents/favorites/"), 1)
    }

    func testLoadRequestsTheUnfilteredRecentList() async {
        // With the filter sub-tabs removed, the recent list is always the
        // unfiltered feed — no is_favorite / is_creator_me query params.
        let viewModel = makeViewModel()
        let recorder = RequestRecorder()
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 200, headers: [:], body: empty, error: nil)
        }

        await viewModel.load()

        // No request carries a filter or explicit ordering query param: the recent list uses the
        // server's default recency order (`-subtree_updated_at` on Docs 6.2.0, `-updated_at` on
        // 6.1.1) and the pinned list uses its own favorite endpoint.
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "is_creator_me"), 0)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "is_favorite"), 0)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "ordering="), 0)
        XCTAssertEqual(recorder.count(ofMethod: "GET") { $0.hasSuffix("/documents/") }, 1)
    }

    func testShowsPinnedSectionReflectsWhetherPinnedDocumentsExist() {
        let viewModel = makeViewModel()
        XCTAssertFalse(viewModel.showsPinnedSection)

        let pinnedBody = Self.paginatedFixture(
            id: "24242424-2424-4242-8242-242424242424", title: "Pinned", isFavorite: true)
        viewModel.pinnedDocuments = [
            try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: pinnedBody).results[0]
        ]
        XCTAssertTrue(viewModel.showsPinnedSection)
    }

    func testFirstRunWithNoLocalListShowsTheLoadingPlaceholder() async {
        // Nothing cached and no pinned rows: the one first-run spinner shows
        // while the fetch is in flight.
        let viewModel = makeViewModel()
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil, releasedBy: gate)
        }

        let load = Task { await viewModel.load() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }

        XCTAssertTrue(viewModel.isLoading, "a true first run with nothing local must show the spinner")

        gate.open()
        await load.value
        XCTAssertFalse(viewModel.isLoading)
    }

    func testFirstRunWithCachedPinnedRowsSuppressesTheLoadingPlaceholder() async {
        // Pinned rows are always visible now (no filter can hide their
        // section), so they count as rows on screen and suppress the first-run
        // spinner even when the recent list was never cached.
        let cache = makeCache()
        let pinnedBody = Self.paginatedFixture(
            id: "25252525-2525-4252-8252-252525252525", title: "Cached Pinned", isFavorite: true)
        cache.savePinnedDocuments(
            [try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: pinnedBody).results[0]])
        let viewModel = makeViewModel(cache: cache)
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil, releasedBy: gate)
        }

        let load = Task { await viewModel.load() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }

        XCTAssertFalse(viewModel.isLoading, "visible pinned rows are no first-run spinner")

        gate.open()
        await load.value
    }

    func testSearchWithEmptyQueryClearsResults() async {
        let viewModel = makeViewModel()
        viewModel.searchResults = []
        viewModel.searchQuery = "   "

        await viewModel.search()

        XCTAssertTrue(viewModel.searchResults.isEmpty)
    }

    func testWorkOfflineSuppressesInlineSearchRequests() async {
        let viewModel = makeViewModel()
        preferences.set(true, forKey: "schrift.workOffline")
        viewModel.searchQuery = "Roadmap"
        let log = RequestRecorder()
        let body = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: body, error: nil)
        }

        await viewModel.search()

        XCTAssertTrue(log.methods.isEmpty)
        XCTAssertNil(viewModel.errorKey)
    }

    func testServerErrorDoesNotMeanOffline() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.load()

        XCTAssertFalse(viewModel.isOffline)
        XCTAssertEqual(viewModel.errorKey, .home_error_load)
    }

    func testSearchWithQueryPopulatesResults() async {
        let viewModel = makeViewModel()
        viewModel.searchQuery = "Q3"
        let body = Self.paginatedFixture(
            id: "33333333-3333-4333-8333-333333333333", title: "Q3 Planning", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        await viewModel.search()

        XCTAssertEqual(viewModel.searchResults.map(\.title), ["Q3 Planning"])
    }

    func testSuccessfulSearchClearsAnEarlierSearchError() async {
        let viewModel = makeViewModel()
        viewModel.searchQuery = "Q3"
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.search()
        XCTAssertEqual(viewModel.errorKey, .home_error_search)

        let body = Self.paginatedFixture(
            id: "33333333-3333-4333-8333-333333333333", title: "Q3 Planning", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        await viewModel.search()

        XCTAssertNil(viewModel.errorKey)
        XCTAssertNil(viewModel.errorDetail)
    }

    func testClearingTheQueryClearsAnEarlierSearchError() async {
        let viewModel = makeViewModel()
        viewModel.searchQuery = "Q3"
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.search()
        XCTAssertEqual(viewModel.errorKey, .home_error_search)

        viewModel.searchQuery = ""
        await viewModel.search()

        XCTAssertNil(viewModel.errorKey)
    }

    func testLoadFailureSetsErrorMessage() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.load()

        XCTAssertNotNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testInitSeedsPinnedAndRecentDocumentsFromCache() {
        let cache = makeCache()
        let pinnedBody = Self.paginatedFixture(
            id: "55555555-5555-4555-8555-555555555555", title: "Cached Pinned", isFavorite: true)
        let recentBody = Self.paginatedFixture(
            id: "66666666-6666-4666-8666-666666666666", title: "Cached Recent", isFavorite: false)
        let pinnedDocument = try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: pinnedBody)
            .results[0]
        let recentDocument = try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: recentBody)
            .results[0]
        cache.savePinnedDocuments([pinnedDocument])
        cache.saveRecentDocuments([recentDocument])

        let viewModel = makeViewModel(cache: cache)

        XCTAssertEqual(viewModel.pinnedDocuments.map(\.title), ["Cached Pinned"])
        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["Cached Recent"])
    }

    func testLoadSavesResultsToCache() async {
        let cache = makeCache()
        let viewModel = makeViewModel(cache: cache)
        let pinnedBody = Self.paginatedFixture(
            id: "77777777-7777-4777-8777-777777777777", title: "Pinned Doc", isFavorite: true)
        let recentBody = Self.paginatedFixture(
            id: "88888888-8888-4888-8888-888888888888", title: "Recent Doc", isFavorite: false)
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            if path.contains("favorite_list") {
                return .init(statusCode: 200, headers: [:], body: pinnedBody, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: recentBody, error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(cache.loadPinnedDocuments().map(\.title), ["Pinned Doc"])
        XCTAssertEqual(cache.loadRecentDocuments()?.map(\.title), ["Recent Doc"])
    }

    func testLoadFailureKeepsCachedDocumentsVisibleAndStaysSilent() async {
        let cache = makeCache()
        let cachedPinnedBody = Self.paginatedFixture(
            id: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", title: "Offline Pinned", isFavorite: true)
        let cachedRecentBody = Self.paginatedFixture(
            id: "cccccccc-cccc-4ccc-8ccc-cccccccccccc", title: "Offline Recent", isFavorite: false)
        let cachedPinnedDocument = try! JSONDecoder.docsAPI.decode(
            PaginatedResponse<Document>.self, from: cachedPinnedBody
        ).results[0]
        let cachedRecentDocument = try! JSONDecoder.docsAPI.decode(
            PaginatedResponse<Document>.self, from: cachedRecentBody
        ).results[0]
        cache.savePinnedDocuments([cachedPinnedDocument])
        cache.saveRecentDocuments([cachedRecentDocument])
        let viewModel = makeViewModel(cache: cache)
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.pinnedDocuments.map(\.title), ["Offline Pinned"])
        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["Offline Recent"])
        // Passive revalidation failures stay silent behind cached rows.
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.isOffline)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testRefreshFailureWithCachedDocumentsSetsErrorMessage() async {
        let cache = makeCache()
        let cachedRecentBody = Self.paginatedFixture(
            id: "13131313-1313-4131-8131-131313131313", title: "Offline Recent", isFavorite: false)
        let cachedRecentDocument = try! JSONDecoder.docsAPI.decode(
            PaginatedResponse<Document>.self, from: cachedRecentBody
        ).results[0]
        cache.saveRecentDocuments([cachedRecentDocument])
        let viewModel = makeViewModel(cache: cache)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.refresh()

        // Pull-to-refresh is the explicit "give me fresh data" path — failures
        // surface even though cached rows stay visible.
        XCTAssertNotNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["Offline Recent"])
    }

    /// SwiftUI may cancel a pull-to-refresh's task mid-fetch; `URLSession` then throws
    /// `URLError.cancelled`, which the client wraps as `.network`. That must read as "no answer",
    /// not as offline or as a failed load.
    func testCancelledRefreshIsNeitherAnErrorNorOffline() async {
        let cache = makeCache()
        let cachedRecentBody = Self.paginatedFixture(
            id: "14141414-1414-4141-8141-141414141414", title: "Cached Recent", isFavorite: false)
        cache.saveRecentDocuments(
            try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: cachedRecentBody).results)
        let viewModel = makeViewModel(cache: cache)
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.cancelled))
        }

        let refresh = Task { await viewModel.refresh() }
        refresh.cancel()
        await refresh.value

        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isOffline)
        XCTAssertFalse(viewModel.offlineStatusEvidence)
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["Cached Recent"])
    }

    func testTransportFailureSetsIsOffline() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        await viewModel.load()

        XCTAssertTrue(viewModel.isOffline)
    }

    func testSessionExpiredLoadIsNotOfflineAndKeepsCachedRows() async {
        // A real 401 raises the app-level re-login sheet (via the client's
        // onSessionExpired hook) — it must not masquerade as offline.
        let cache = makeCache()
        let cachedBody = Self.paginatedFixture(
            id: "17171717-1717-4171-8171-171717171717", title: "Cached Doc", isFavorite: false)
        let cachedDocument = try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: cachedBody)
            .results[0]
        cache.saveRecentDocuments([cachedDocument])
        let viewModel = makeViewModel(cache: cache)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 401, headers: [:], body: Data(), error: nil) }

        await viewModel.load()

        XCTAssertFalse(viewModel.isOffline)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["Cached Doc"])
    }

    func testSessionExpiredLoadClearsStaleOfflineFromEarlierFailure() async {
        // Device offline → back online but the server session has since died:
        // the 401 must clear the stale offline flag, not leave it stuck true
        // while the user waits on the re-login sheet.
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        await viewModel.load()
        XCTAssertTrue(viewModel.isOffline)

        MockURLProtocol.stubHandler = { _ in .init(statusCode: 401, headers: [:], body: Data(), error: nil) }
        await viewModel.load()

        XCTAssertFalse(viewModel.isOffline)
    }

    func testSessionExpiredLoadShowsNoErrorEvenWhenUserInitiated() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 401, headers: [:], body: Data(), error: nil) }

        await viewModel.refresh()

        XCTAssertFalse(viewModel.isOffline)
        XCTAssertNil(viewModel.errorKey)
    }

    func testLoadSuccessKeepsIsOfflineFalse() async {
        let viewModel = makeViewModel()
        let pinnedBody = Self.paginatedFixture(
            id: "dddddddd-dddd-4ddd-8ddd-dddddddddddd", title: "Pinned Doc", isFavorite: true)
        let recentBody = Self.paginatedFixture(
            id: "eeeeeeee-eeee-4eee-8eee-eeeeeeeeeeee", title: "Recent Doc", isFavorite: false)
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            if path.contains("favorite_list") {
                return .init(statusCode: 200, headers: [:], body: pinnedBody, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: recentBody, error: nil)
        }

        await viewModel.load()

        XCTAssertFalse(viewModel.isOffline)
    }

    func testLoadSuccessAfterFailureClearsIsOffline() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        await viewModel.load()
        XCTAssertTrue(viewModel.isOffline)

        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: empty, error: nil) }
        await viewModel.load()

        XCTAssertFalse(viewModel.isOffline)
    }

    func testFirstRunFailureShowsErrorDespitePinnedRows() async {
        let cache = makeCache()
        let pinnedBody = Self.paginatedFixture(
            id: "16161616-1616-4161-8161-161616161616", title: "Cached Pinned", isFavorite: true)
        let pinnedDocument = try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: pinnedBody)
            .results[0]
        cache.savePinnedDocuments([pinnedDocument])
        let viewModel = makeViewModel(cache: cache)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        // First-ever load with no cached recent list: cached pinned rows are no
        // evidence the recent feed loaded, so a total failure must not be silent.
        await viewModel.load()

        XCTAssertNotNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isOffline)
    }

    func testWorkOfflinePreferenceServesCacheWithoutNetwork() async {
        let cache = makeCache()
        let pinnedBody = Self.paginatedFixture(
            id: "18181818-1818-4181-8181-181818181818", title: "Offline Pinned", isFavorite: true)
        let recentBody = Self.paginatedFixture(
            id: "19191919-1919-4191-8191-191919191919", title: "Offline Recent", isFavorite: false)
        cache.savePinnedDocuments([
            try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: pinnedBody).results[0]
        ])
        cache.saveRecentDocuments(
            [try! JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: recentBody).results[0]])
        preferences.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel(cache: cache)
        let recorder = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(recorder.methods.count, 0, "work offline must never hit the network")
        XCTAssertEqual(viewModel.pinnedDocuments.map(\.title), ["Offline Pinned"])
        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["Offline Recent"])
        XCTAssertTrue(viewModel.isOffline)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testWorkOfflineWithNoCacheDoesNotClaimEmpty() async {
        // Fresh install under Work Offline with nothing cached: the list is
        // unknown, so it must not read as a real empty result.
        let cache = makeCache()
        preferences.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel(cache: cache)

        await viewModel.load()

        XCTAssertFalse(viewModel.isCurrentListKnown, "a never-fetched list must not masquerade as empty")
        XCTAssertTrue(viewModel.recentDocuments.isEmpty)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.isOffline)
    }

    /// The reconnect/foreground triggers call `viewModel.syncPendingDrafts()`; it
    /// must forward to the save coordinator (which does the actual replay).
    func testSyncPendingDraftsForwardsToTheCoordinator() async {
        let documentID = UUID(uuidString: "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b")!
        let suiteName = "HomeViewModelTests.forwarding.\(UUID().uuidString)"
        let draftStore = PendingDraftStore(
            userDefaults: UserDefaults(suiteName: suiteName)!, serverOrigin: "https://docs.example.org")
        SignedInUserStore(userDefaults: UserDefaults(suiteName: suiteName)!).remember(UUID())
        // Isolated content cache so the successful replay's write-through doesn't
        // leak a JSON file into the real Application Support directory.
        let cacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HomeViewModelTests.forwarding.\(UUID().uuidString)", isDirectory: true)
        defer {
            UserDefaults(suiteName: suiteName)?.removePersistentDomain(forName: suiteName)
            try? FileManager.default.removeItem(at: cacheDir)
        }
        // A draft "now" is newer than the 2026-01-15 fixture → tolerance replay.
        draftStore.save(PendingDraft(documentID: documentID, title: "Doc", markdown: "# Draft", updatedAt: Date()))
        let log = RequestRecorder()
        let contentBody = Data(
            """
            {"id": "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b", "title": "Doc", "content": "# Server", "created_at": "2026-01-15T10:30:00Z", "updated_at": "2026-01-15T10:30:00Z"}
            """.utf8)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "GET", url.contains("formatted-content") {
                return .init(statusCode: 200, headers: [:], body: contentBody, error: nil)
            }
            return .init(statusCode: 204, headers: [:], body: Data(), error: nil)  // PATCH
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: draftStore,
            // Isolated: `cachedDocs6Org()` reads this suite's config store, so a config cached
            // in `UserDefaults.standard` cannot route this replay natively. The replica store
            // is isolated with it — an empty marker beside the real Application Support
            // directory would read every document as native-owned and skip the replay.
            replicaStore: ReplicaStore(
                directory: cacheDir.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: UserDefaults(suiteName: suiteName)!)),
            contentCache: DocumentContentCacheStore(directory: cacheDir),
            listCache: DocumentCacheStore(userDefaults: UserDefaults(suiteName: suiteName)!),
            backgroundTasks: .noop, sleep: neverSleep)
        let viewModel = HomeViewModel(
            client: client, cache: makeCache(), saveCoordinator: coordinator, userDefaults: preferences)

        await viewModel.syncPendingDrafts()

        // Forwarded: the draft was replayed and cleared, and a content PATCH fired.
        await waitUntil { draftStore.draft(for: documentID) == nil }
        XCTAssertGreaterThanOrEqual(log.count(ofMethod: "PATCH", urlContaining: "/content/"), 1)
    }

    /// "Available offline" is a promise about the page, not about the connection.
    func testOnlyAPageWhoseTextIsOnThisDeviceOpensOffline() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let defaults = try XCTUnwrap(preferences)
        let contents = DocumentContentCacheStore(directory: directory)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults),
            replicaStore: ReplicaStore(
                directory: directory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            contentCache: contents, listCache: DocumentCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)
        let viewModel = HomeViewModel(
            client: client, cache: makeCache(), saveCoordinator: coordinator, userDefaults: preferences)
        let read = UUID()
        contents.save(CachedDocumentContent(documentID: read, title: "Read", markdown: "Text", syncedAt: Date()))

        XCTAssertTrue(viewModel.opensOffline(read))
        XCTAssertFalse(viewModel.opensOffline(UUID()), "a page never opened here must not say it is")

        contents.remove(documentID: read)
        await viewModel.load()
        XCTAssertFalse(viewModel.opensOffline(read), "a load asks this device again")
    }

    // MARK: - Error retention across silent reloads

    private func seedCachedRecents(_ cache: DocumentCacheStore) throws {
        let body = Self.paginatedFixture(
            id: "66666666-6666-4666-8666-666666666666", title: "Cached Recent", isFavorite: false)
        let document = try XCTUnwrap(
            JSONDecoder.docsAPI.decode(PaginatedResponse<Document>.self, from: body).results.first)
        cache.saveRecentDocuments([document])
    }

    func testVisibleErrorSurvivesASilentReloadThatFailsQuietly() async throws {
        let cache = makeCache()
        try seedCachedRecents(cache)
        let viewModel = makeViewModel(cache: cache)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.refresh()
        XCTAssertEqual(viewModel.errorKey, .home_error_load)

        // A silent revalidation behind cached rows raises no error of its own, and must not
        // blink the visible one away either.
        await viewModel.load()

        XCTAssertEqual(viewModel.errorKey, .home_error_load)
    }

    func testVisibleErrorIsClearedByASilentReloadThatSucceeds() async throws {
        let cache = makeCache()
        try seedCachedRecents(cache)
        let viewModel = makeViewModel(cache: cache)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.refresh()
        XCTAssertNotNil(viewModel.errorKey)
        let body = Self.paginatedFixture(
            id: "22222222-2222-4222-8222-222222222222", title: "Recent Doc", isFavorite: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        await viewModel.load()

        XCTAssertNil(viewModel.errorKey)
        XCTAssertNil(viewModel.errorDetail)
    }

    /// Another server's cached lists are not this server's: offline, Home shows none of them and
    /// keeps its never-fetched state, while a document created here still shows (it comes from the
    /// pending create, never the list cache).
    func testAnotherServersCachedListsAreNotShownButLocalRowsAre() async throws {
        let cache = makeCache()
        let otherServer = DocumentCacheStore(
            userDefaults: cache.userDefaults, serverOrigin: "https://other.example.org")
        let rows = try JSONDecoder.docsAPI.decode(
            PaginatedResponse<Document>.self,
            from: Self.paginatedFixture(
                id: "5a5a5a5a-5a5a-4a5a-8a5a-5a5a5a5a5a5a", title: "Other Server Doc", isFavorite: true)
        ).results
        otherServer.savePinnedDocuments(rows)
        otherServer.saveRecentDocuments(rows)
        preferences.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel(cache: cache, signedInUser: makeSignedInUser(), docs6Config: true)

        await viewModel.load()

        XCTAssertEqual(viewModel.pinnedDocuments, [], "another server's pinned list is not this server's")
        XCTAssertEqual(viewModel.recentDocuments, [], "nor its recents")
        XCTAssertFalse(viewModel.isCurrentListKnown, "this server's list was never fetched")

        _ = await viewModel.createDocument()

        XCTAssertEqual(viewModel.recentDocuments.map(\.title), [""], "a local row still shows")
    }

    /// The first fetch on this server replaces the other server's list in the shared key, and the
    /// other server no longer reads it: it re-downloads when signed in there again.
    func testAFetchReplacesAnotherServersCachedList() async throws {
        let cache = makeCache()
        let otherServer = DocumentCacheStore(
            userDefaults: cache.userDefaults, serverOrigin: "https://other.example.org")
        otherServer.saveRecentDocuments(
            try JSONDecoder.docsAPI.decode(
                PaginatedResponse<Document>.self,
                from: Self.paginatedFixture(
                    id: "5a5a5a5a-5a5a-4a5a-8a5a-5a5a5a5a5a5a", title: "Other Server Doc", isFavorite: false)
            ).results)
        let recentBody = Self.paginatedFixture(
            id: "22222222-2222-4222-8222-222222222222", title: "This Server Doc", isFavorite: false)
        let emptyBody = Data(#"{"count": 0, "next": null, "previous": null, "results": []}"#.utf8)
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            return .init(
                statusCode: 200, headers: [:], body: path.contains("favorite_list") ? emptyBody : recentBody,
                error: nil)
        }
        let viewModel = makeViewModel(cache: cache)

        await viewModel.load()

        XCTAssertEqual(viewModel.recentDocuments.map(\.title), ["This Server Doc"])
        XCTAssertEqual(cache.loadRecentDocuments()?.map(\.title), ["This Server Doc"])
        XCTAssertNil(otherServer.loadRecentDocuments(), "the other server's list was dropped, to re-download there")
    }

    /// Production builds Home's list cache itself, bound to its client's server.
    func testTheDefaultListCacheIsBoundToTheClientsServer() throws {
        let client = DocsAPIClient(
            baseURL: try XCTUnwrap(URL(string: "https://other.example.org/api/v1.0/")),
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })

        let viewModel = HomeViewModel(
            client: client, saveCoordinator: makeViewModel().saveCoordinator, userDefaults: preferences,
            signedInUser: makeSignedInUser(), cachedUser: CurrentUserCacheStore(userDefaults: preferences))

        XCTAssertEqual(viewModel.cache.serverOrigin, "https://other.example.org")
    }

    func testLoadFetchesAll45PinnedDocumentsAcrossPagesOnBothRoutes() async {
        let pages: [Int: Data] = [
            1: documentPageFixture(Array(1...20), count: 45, hasNext: true, favorites: Set(1...20)),
            2: documentPageFixture(Array(21...40), count: 45, hasNext: true, favorites: Set(21...40)),
            3: documentPageFixture(Array(41...45), count: 45, hasNext: false, favorites: Set(41...45)),
        ]
        let empty = Self.emptyFixture
        for version in ["5.6.1", "5.7.0"] {
            let cache = makeCache()
            let viewModel = makeViewModel(cache: cache)
            let config = #"{"RELEASE_VERSION":"\#(version)"}"#.data(using: .utf8)!
            MockURLProtocol.stubHandler = { request in
                let path = request.url?.path ?? ""
                if path.hasSuffix("/config") {
                    return .init(statusCode: 200, headers: [:], body: config, error: nil)
                }
                if path.hasSuffix("/favorite_list") || path.hasSuffix("/favorites") {
                    let page = requestedPage(request) ?? 1
                    return .init(statusCode: 200, headers: [:], body: pages[page] ?? Data(), error: nil)
                }
                return .init(statusCode: 200, headers: [:], body: empty, error: nil)
            }

            await viewModel.load()

            XCTAssertEqual(viewModel.pinnedDocuments.map(\.title), pagedTitles(1...45), version)
            XCTAssertEqual(cache.loadPinnedDocuments().map(\.title), pagedTitles(1...45), version)
        }
    }

    func testLoadFailureOnPinnedPage2KeepsOldPinnedRowsAndCache() async {
        let cache = makeCache()
        let viewModel = makeViewModel(cache: cache)
        let initialPinned = documentPageFixture([1, 2], count: 2, hasNext: false, favorites: [1, 2])
        let empty = Self.emptyFixture
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            let body = (path.hasSuffix("/favorite_list") || path.hasSuffix("/favorites")) ? initialPinned : empty
            return .init(statusCode: 200, headers: [:], body: body, error: nil)
        }
        await viewModel.load()
        XCTAssertEqual(viewModel.pinnedDocuments.map(\.title), ["Doc 1", "Doc 2"], "precondition")

        let pinnedPage1 = documentPageFixture(Array(1...20), count: 45, hasNext: true, favorites: Set(1...20))
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("/favorite_list") || path.hasSuffix("/favorites") {
                if requestedPage(request) == nil {
                    return .init(statusCode: 200, headers: [:], body: pinnedPage1, error: nil)
                }
                return .init(statusCode: 503, headers: [:], body: Data(), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: empty, error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.pinnedDocuments.map(\.title), ["Doc 1", "Doc 2"], "keeps previous rows")
        XCTAssertEqual(cache.loadPinnedDocuments().map(\.title), ["Doc 1", "Doc 2"], "never caches a partial list")
    }
}
