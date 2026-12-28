import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class SharedViewModelTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!

    private var cache: DocumentCacheStore!
    private var cacheSuiteName: String!
    private var preferences: UserDefaults!
    private var preferencesSuiteName: String!

    override func setUp() async throws {
        try await super.setUp()
        cacheSuiteName = "SharedViewModelTests.\(UUID().uuidString)"
        cache = DocumentCacheStore(userDefaults: UserDefaults(suiteName: cacheSuiteName)!)
        preferencesSuiteName = "SharedViewModelTests.preferences.\(UUID().uuidString)"
        preferences = UserDefaults(suiteName: preferencesSuiteName)!
    }

    private final class FakePath: @unchecked Sendable {
        var update: (@Sendable (Bool) -> Void)?
    }

    /// An availability whose network path the test drives through `path.update`.
    private func makeAvailability() -> (OnlineAvailability, FakePath) {
        let path = FakePath()
        let connectivity = ConnectivityMonitor(
            monitoring: NetworkPathMonitoring { update in
                path.update = update
                return {}
            })
        return (OnlineAvailability(connectivity: connectivity, userDefaults: preferences), path)
    }

    private func makeViewModel(availability: OnlineAvailability) -> SharedViewModel {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        return SharedViewModel(client: client, cache: cache, userDefaults: preferences, availability: availability)
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        UserDefaults(suiteName: cacheSuiteName)?.removePersistentDomain(forName: cacheSuiteName)
        preferences.removePersistentDomain(forName: preferencesSuiteName)
        try await super.tearDown()
    }

    private func makeViewModel() -> SharedViewModel {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        return SharedViewModel(client: client, cache: cache, userDefaults: preferences)
    }

    nonisolated private static func paginatedFixture(id: String, title: String) -> Data {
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
                    "is_favorite": false
                }
            ]
        }
        """.data(using: .utf8)!
    }

    private func decodeDocument(id: String, title: String) throws -> Document {
        try XCTUnwrap(
            JSONDecoder.docsAPI
                .decode(PaginatedResponse<Document>.self, from: Self.paginatedFixture(id: id, title: title))
                .results.first)
    }

    // The accesses `list` action is not paginated — the backend returns a bare
    // JSON array, not a `{count, results}` envelope.
    nonisolated private static func accessesFixture(userID: String, fullName: String) -> Data {
        """
        [
            { "id": "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa",
              "user": { "id": "\(userID)", "email": "u@x.io", "full_name": "\(fullName)", "short_name": "U" },
              "team": null, "role": "owner" }
        ]
        """.data(using: .utf8)!
    }

    func testLoadPopulatesTheSingleList() async {
        let viewModel = makeViewModel()
        let list = Self.paginatedFixture(id: "11111111-1111-4111-8111-111111111111", title: "With Me Doc")
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/accesses/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Self.accessesFixture(
                        userID: "55555555-5555-4555-8555-555555555555", fullName: "Amandine Salambo"),
                    error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: list, error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.documents.map(\.title), ["With Me Doc"])
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isOffline)
    }

    func testLoadRequestsSharedWithMeNotCreatorMe() async {
        let viewModel = makeViewModel()
        let recorder = RequestRecorder()
        let list = Self.paginatedFixture(id: "11111111-1111-4111-8111-111111111111", title: "With Me Doc")
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            let url = request.url?.absoluteString ?? ""
            if url.contains("/accesses/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Self.accessesFixture(
                        userID: "55555555-5555-4555-8555-555555555555", fullName: "Amandine Salambo"),
                    error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: list, error: nil)
        }

        await viewModel.load()

        // The list request asks explicitly for documents NOT created by me, omitting `ordering` so
        // Docs 6.2.0 defaults to `-subtree_updated_at` and Docs 6.1.1 defaults to `-updated_at`.
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=false"), 1)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=true"), 0)
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "ordering="), 0)
    }

    func testEnrichmentPopulatesMembersAndCreatorName() async {
        let viewModel = makeViewModel()
        let docID = "11111111-1111-4111-8111-111111111111"
        let creatorID = "11111111-1111-4111-8111-111111111111"
        // A list whose `creator` matches the access user, so "Shared by" resolves.
        let list = """
            {"count":1,"next":null,"previous":null,"results":[
              {"id":"\(docID)","title":"Q2 roadmap","excerpt":null,"abilities":{},
               "computed_link_reach":"restricted","computed_link_role":null,
               "created_at":"2026-01-15T10:30:00Z","creator":"\(creatorID)","depth":1,
               "link_role":"reader","link_reach":"restricted","numchild":0,"path":"0001",
               "updated_at":"2026-01-15T10:30:00Z","user_role":"owner","is_favorite":false}]}
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/accesses/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Self.accessesFixture(userID: creatorID, fullName: "Amandine Salambo"), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: list, error: nil)
        }

        await viewModel.load()

        let id = UUID(uuidString: docID)!
        await waitUntil { viewModel.enrichment[id] != nil }
        XCTAssertEqual(viewModel.enrichment[id]?.sharedByName, "Amandine Salambo")
        XCTAssertEqual(viewModel.enrichment[id]?.memberNames, ["Amandine Salambo"])
    }

    /// The answers are written to `enrichment` in batches, so two things have to hold: a batch
    /// boundary drops nobody, and a slow answer holds back only the rows in its own batch.
    func testABatchedEnrichmentEnrichesEveryRowWithoutWaitingForTheSlowest() async throws {
        let viewModel = makeViewModel()
        // More rows than a batch.
        let ids = (1...6).map { String(format: "11111111-1111-4111-8111-%012d", $0) }
        let rows = ids.map { id in
            """
            {"id":"\(id)","title":"Doc \(id.suffix(2))","excerpt":null,"abilities":{},
             "computed_link_reach":"restricted","computed_link_role":null,
             "created_at":"2026-01-15T10:30:00Z","creator":null,"depth":1,
             "link_role":"reader","link_reach":"restricted","numchild":0,"path":"0001",
             "updated_at":"2026-01-15T10:30:00Z","user_role":"owner","is_favorite":false}
            """
        }.joined(separator: ",")
        let list = #"{"count":6,"next":null,"previous":null,"results":["# + rows + "]}"
        // The last row's accesses are held open, so the batch before it has to land without it.
        let gate = MockURLProtocol.ResponseGate()
        let heldID = try XCTUnwrap(ids.last)
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/accesses/") {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Self.accessesFixture(
                        userID: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa", fullName: "Amandine Salambo"),
                    error: nil, releasedBy: url.contains(heldID) ? gate : nil)
            }
            return .init(statusCode: 200, headers: [:], body: list.data(using: .utf8)!, error: nil)
        }

        let load = Task { await viewModel.load() }
        await waitUntil { viewModel.enrichment.count >= sharedEnrichmentBatchSize }
        XCTAssertLessThan(viewModel.enrichment.count, ids.count, "the held answer is still in hand")

        gate.open()
        await load.value

        XCTAssertEqual(viewModel.enrichment.count, ids.count)
        XCTAssertTrue(
            viewModel.enrichment.values.allSatisfy { $0.memberNames == ["Amandine Salambo"] },
            "every row's people landed")
    }

    func testEnrichmentFailureLeavesRowUnenrichedWithoutError() async {
        let viewModel = makeViewModel()
        let list = Self.paginatedFixture(id: "11111111-1111-4111-8111-111111111111", title: "With Me Doc")
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/accesses/") {
                return .init(statusCode: 403, headers: [:], body: Data(#"{"detail":"No"}"#.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: list, error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(viewModel.documents.map(\.title), ["With Me Doc"])
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isOffline)
        XCTAssertNil(viewModel.enrichment[UUID(uuidString: "11111111-1111-4111-8111-111111111111")!])
    }

    func testSeedsFromCacheSynchronouslyOnInit() throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let viewModel = makeViewModel()
        XCTAssertEqual(viewModel.documents.map(\.title), ["Cached Doc"])
        XCTAssertTrue(viewModel.showsDocumentList)
        XCTAssertFalse(viewModel.showsLoadingPlaceholder)
    }

    func testListFailureWithNoCacheIsLoudAndOffline() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        await viewModel.load()
        XCTAssertEqual(viewModel.errorKey, .shared_error_load)
        XCTAssertTrue(viewModel.isOffline)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testListFailureWithCacheIsSilent() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        await viewModel.load()
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.isOffline)
        XCTAssertEqual(viewModel.documents.map(\.title), ["Cached Doc"])
    }

    func testServerErrorWithPathUpDoesNotMarkOffline() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.load()
        XCTAssertEqual(viewModel.errorKey, .shared_error_load)
        XCTAssertFalse(viewModel.isOffline, "an HTTP error is not evidence the network is down")
    }

    func testRefreshFailureWithCacheIsLoud() async throws {
        // Explicit pull-to-refresh surfaces failures even behind cached rows.
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        await viewModel.refresh()
        XCTAssertEqual(viewModel.errorKey, .shared_error_load)
        XCTAssertTrue(viewModel.isOffline)
    }

    /// A pull-to-refresh whose task SwiftUI cancels learned nothing: no error, not offline.
    func testCancelledRefreshIsNeitherAnErrorNorOffline() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.cancelled))
        }
        let refresh = Task { await viewModel.refresh() }
        refresh.cancel()
        await refresh.value
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isOffline)
        XCTAssertFalse(viewModel.isLoading)
        XCTAssertEqual(viewModel.documents.map(\.title), ["Cached Doc"])
    }

    func testWorkOfflineServesCacheWithoutNetwork() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Offline Doc")
        ])
        preferences.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.load()
        XCTAssertEqual(viewModel.documents.map(\.title), ["Offline Doc"])
        XCTAssertTrue(viewModel.isOffline)
    }

    func testSessionExpiredKeepsCacheSilently() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 401, headers: [:], body: Data(), error: nil) }
        await viewModel.load()
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isOffline)
        XCTAssertEqual(viewModel.documents.map(\.title), ["Cached Doc"])
    }

    func testSessionExpiredRefreshShowsNoError() async {
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 401, headers: [:], body: Data(), error: nil) }
        await viewModel.refresh()
        XCTAssertFalse(viewModel.isOffline)
        XCTAssertNil(viewModel.errorKey)
    }

    nonisolated private static func listFixture(id: String, title: String, creator: String) -> Data {
        """
        {"count":1,"next":null,"previous":null,"results":[
          {"id":"\(id)","title":"\(title)","excerpt":null,"abilities":{},
           "computed_link_reach":"restricted","computed_link_role":null,
           "created_at":"2026-01-15T10:30:00Z","creator":"\(creator)","depth":1,
           "link_role":"reader","link_reach":"restricted","numchild":0,"path":"0001",
           "updated_at":"2026-01-15T10:30:00Z","user_role":"owner","is_favorite":false}]}
        """.data(using: .utf8)!
    }

    func testReloadPrunesEnrichmentForRemovedDocuments() async {
        let viewModel = makeViewModel()
        let docA = "11111111-1111-4111-8111-111111111111"
        let docB = "22222222-2222-4222-8222-222222222222"

        // First load: list = [A], A is its own creator, so A gets enriched.
        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.contains("/accesses/") == true {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Self.accessesFixture(userID: docA, fullName: "Amandine Salambo"), error: nil)
            }
            return .init(
                statusCode: 200, headers: [:], body: Self.listFixture(id: docA, title: "Doc A", creator: docA),
                error: nil)
        }
        await viewModel.load()
        XCTAssertNotNil(viewModel.enrichment[UUID(uuidString: docA)!])

        // Second load: list = [B] only. A dropped out ⇒ its enrichment is pruned.
        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.contains("/accesses/") == true {
                return .init(statusCode: 403, headers: [:], body: Data(), error: nil)
            }
            return .init(
                statusCode: 200, headers: [:], body: Self.paginatedFixture(id: docB, title: "Doc B"), error: nil)
        }
        await viewModel.load()

        XCTAssertEqual(viewModel.documents.map(\.id), [UUID(uuidString: docB)!])
        XCTAssertNil(viewModel.enrichment[UUID(uuidString: docA)!])
    }

    func testReloadOverwritesEnrichmentWithFreshData() async {
        let viewModel = makeViewModel()
        let docA = "11111111-1111-4111-8111-111111111111"

        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.contains("/accesses/") == true {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Self.accessesFixture(userID: docA, fullName: "Old Name"), error: nil)
            }
            return .init(
                statusCode: 200, headers: [:], body: Self.listFixture(id: docA, title: "Doc A", creator: docA),
                error: nil)
        }
        await viewModel.load()
        XCTAssertEqual(viewModel.enrichment[UUID(uuidString: docA)!]?.memberNames, ["Old Name"])

        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.contains("/accesses/") == true {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Self.accessesFixture(userID: docA, fullName: "New Name"), error: nil)
            }
            return .init(
                statusCode: 200, headers: [:], body: Self.listFixture(id: docA, title: "Doc A", creator: docA),
                error: nil)
        }
        await viewModel.refresh()

        XCTAssertEqual(viewModel.enrichment[UUID(uuidString: docA)!]?.memberNames, ["New Name"])
        XCTAssertEqual(viewModel.enrichment[UUID(uuidString: docA)!]?.sharedByName, "New Name")
    }

    func testEmptyListIsKnownAndShowsList() async {
        let viewModel = makeViewModel()
        let empty = Data(#"{"count":0,"next":null,"previous":null,"results":[]}"#.utf8)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: empty, error: nil) }

        await viewModel.load()

        XCTAssertTrue(viewModel.documents.isEmpty)
        XCTAssertTrue(viewModel.showsDocumentList)
        XCTAssertTrue(viewModel.showsEmptyState)
        XCTAssertFalse(viewModel.showsLoadingPlaceholder)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isOffline)
    }

    func testEmptyStateNeedsAKnownListWithoutError() async throws {
        let viewModel = makeViewModel()
        XCTAssertFalse(viewModel.showsEmptyState, "a never-fetched list is not known to be empty")

        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        await viewModel.load()
        XCTAssertFalse(viewModel.showsEmptyState, "a failed load shows its error, not the empty state")

        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        XCTAssertFalse(makeViewModel().showsEmptyState, "a list with rows is not empty")
    }

    func testLoadSuccessWritesListThrough() async {
        let viewModel = makeViewModel()
        let list = Self.paginatedFixture(id: "77777777-7777-4777-8777-777777777777", title: "With Me Doc")
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/accesses/") {
                return .init(statusCode: 403, headers: [:], body: Data(), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: list, error: nil)
        }

        await viewModel.load()

        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.map(\.title), ["With Me Doc"])
    }

    // MARK: - Rows for documents whose deletion is queued

    /// The Shared tab reads the coordinator too, so a document deleted from its own screen
    /// stops looking alive here — and offers the undo — without waiting for a list fetch.
    func testARowIsAnnotatedOnceItsDeletionIsQueued() {
        let suiteName = "SharedViewModelTests.coordinator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let replicaDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SharedViewModelTests.\(UUID().uuidString)", isDirectory: true)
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
        let viewModel = SharedViewModel(
            client: client, cache: cache, userDefaults: preferences,
            saveCoordinator: coordinator, signedInUser: signedIn)
        let document = Document(
            id: UUID(), title: "Doomed", excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: false, depth: 1, numchild: 0,
            path: "0001", createdAt: Date(), updatedAt: Date(), userRole: nil, creator: nil)
        XCTAssertFalse(viewModel.isDeletePending(document))

        coordinator.recordPendingDelete(documentID: document.id, ownerUserID: user)
        XCTAssertTrue(viewModel.isDeletePending(document))

        // And never another account's deletion — these caches outlive sign-out.
        let other = SharedViewModel(
            client: client, cache: cache, userDefaults: preferences,
            saveCoordinator: coordinator,
            signedInUser: SignedInUserStore(userDefaults: UserDefaults(suiteName: suiteName + ".other")!))
        XCTAssertFalse(other.isDeletePending(document))
        UserDefaults(suiteName: suiteName + ".other")?.removePersistentDomain(forName: suiteName + ".other")
    }

    /// Without a coordinator — every `#Preview` and any screen that has none — the predicate
    /// simply answers false rather than trapping.
    func testARowIsNeverAnnotatedWithoutACoordinator() {
        let document = Document(
            id: UUID(), title: "Doc", excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: false, depth: 1, numchild: 0,
            path: "0001", createdAt: Date(), updatedAt: Date(), userRole: nil, creator: nil)

        XCTAssertFalse(makeViewModel().isDeletePending(document))
    }

    // MARK: - Connectivity

    func testPathDownServesCacheWithNoRequestAndNoError() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let (availability, path) = makeAvailability()
        let viewModel = makeViewModel(availability: availability)
        let recorder = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        path.update?(false)
        await waitUntil { availability.isOffline }

        await viewModel.refresh()

        XCTAssertEqual(recorder.count(ofMethod: "GET"), 0)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.isOffline, "the banner follows the live path, not a latched fetch failure")
        XCTAssertFalse(viewModel.isLoading)
    }

    func testReconnectLoadFetchesAndClearsTheOfflineState() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let (availability, path) = makeAvailability()
        let viewModel = makeViewModel(availability: availability)
        let list = Self.paginatedFixture(id: "22222222-2222-4222-8222-222222222222", title: "Fresh Doc")
        let recorder = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            if (request.url?.absoluteString ?? "").contains("/accesses/") {
                return .init(statusCode: 200, headers: [:], body: Data("[]".utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: list, error: nil)
        }
        path.update?(false)
        await waitUntil { availability.isOffline }
        await viewModel.load()
        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=false"), 0)

        path.update?(true)
        await waitUntil { !availability.isOffline }
        await viewModel.load()

        XCTAssertEqual(recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=false"), 1)
        XCTAssertEqual(viewModel.documents.map(\.title), ["Fresh Doc"])
        XCTAssertFalse(viewModel.isOffline)
        XCTAssertNil(viewModel.errorKey)
    }

    func testAResponseThatCrossedAnOfflineOnlineFlipIsDiscarded() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let (availability, path) = makeAvailability()
        let viewModel = makeViewModel(availability: availability)
        let list = Self.paginatedFixture(id: "22222222-2222-4222-8222-222222222222", title: "Stale Doc")
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 200, headers: [:], body: list, error: nil, releasedBy: gate)
        }

        let load = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=false") == 1 }
        path.update?(false)
        await waitUntil { availability.isOffline }
        path.update?(true)
        await waitUntil { !availability.isOffline }
        gate.open()
        await load.value

        XCTAssertEqual(viewModel.documents.map(\.title), ["Cached Doc"], "the crossing response is not installed")
        XCTAssertEqual(cache.loadSharedWithMeDocuments()?.map(\.title), ["Cached Doc"], "nor cached")
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isLoading)
    }

    func testAFailureThatCrossedAnOfflineOnlineFlipShowsNoError() async {
        let (availability, path) = makeAvailability()
        let viewModel = makeViewModel(availability: availability)
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil, releasedBy: gate)
        }

        let load = Task { await viewModel.load() }
        await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "is_creator_me=false") == 1 }
        path.update?(false)
        await waitUntil { availability.isOffline }
        path.update?(true)
        await waitUntil { !availability.isOffline }
        gate.open()
        await load.value

        XCTAssertNil(viewModel.errorKey, "a failure that crossed an availability flip is discarded")
        XCTAssertFalse(viewModel.isLoading)
    }

    // MARK: - Error retention across silent reloads

    func testVisibleErrorSurvivesASilentReloadThatFailsQuietly() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.refresh()
        XCTAssertEqual(viewModel.errorKey, .shared_error_load)

        await viewModel.load()

        XCTAssertEqual(viewModel.errorKey, .shared_error_load, "a silent reload must not blink the error away")
    }

    func testVisibleErrorIsClearedByASilentReloadThatSucceeds() async throws {
        cache.saveSharedWithMeDocuments([
            try decodeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Cached Doc")
        ])
        let viewModel = makeViewModel()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.refresh()
        XCTAssertNotNil(viewModel.errorKey)
        let body = Self.listFixture(
            id: "22222222-2222-4222-8222-222222222222", title: "Fresh Doc",
            creator: "33333333-3333-4333-8333-333333333333")
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        await viewModel.load()

        XCTAssertNil(viewModel.errorKey)
    }

    /// Production builds the Shared list cache itself, bound to its client's server.
    func testTheDefaultListCacheIsBoundToTheClientsServer() throws {
        let client = DocsAPIClient(
            baseURL: try XCTUnwrap(URL(string: "https://other.example.org/api/v1.0/")),
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })

        let viewModel = SharedViewModel(client: client, userDefaults: preferences)

        XCTAssertEqual(viewModel.cache.serverOrigin, "https://other.example.org")
    }
}
