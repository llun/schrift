import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class OfflineAvailabilityTests: XCTestCase {
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private var suite: String!
    private var defaults: UserDefaults!
    private var directory: URL!
    private var path: FakePath!
    private var connectivity: ConnectivityMonitor!
    private var availability: OnlineAvailability!
    private var client: DocsAPIClient!
    private var cache: DocumentContentCacheStore!
    private var drafts: PendingDraftStore!
    private var coordinator: DocumentSaveCoordinator!

    private final class FakePath: @unchecked Sendable {
        var update: (@Sendable (Bool) -> Void)?
    }

    override func setUp() async throws {
        try await super.setUp()
        suite = "OfflineAvailabilityTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        let fake = FakePath()
        path = fake
        connectivity = ConnectivityMonitor(
            monitoring: NetworkPathMonitoring { update in
                fake.update = update
                return {}
            })
        availability = OnlineAvailability(connectivity: connectivity, userDefaults: defaults)
        client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!,
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        cache = DocumentContentCacheStore(directory: directory)
        SignedInUserStore(userDefaults: defaults).remember(UUID())
        drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        coordinator = DocumentSaveCoordinator(
            client: client, draftStore: drafts,
            replicaStore: ReplicaStore(
                directory: directory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            contentCache: cache,
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        coordinator = nil
        client = nil
        availability = nil
        connectivity = nil
        try await super.tearDown()
    }

    private func workOffline(_ value: Bool) {
        defaults.set(value, forKey: "schrift.workOffline")
        availability.preferencesChanged()
    }

    private func disconnect() async {
        path.update?(false)
        await waitUntil { self.availability.isOffline }
    }

    private func reconnect() async {
        path.update?(true)
        await waitUntil { !self.availability.isOffline }
    }

    private func search() -> SearchViewModel {
        SearchViewModel(client: client, store: RecentSearchesStore(userDefaults: defaults), availability: availability)
    }

    private func home() -> HomeViewModel {
        HomeViewModel(
            client: client, cache: DocumentCacheStore(userDefaults: defaults), saveCoordinator: coordinator,
            userDefaults: defaults, availability: availability)
    }

    private var page: Data {
        Data(
            """
            {"count":1,"results":[{"id":"11111111-1111-4111-8111-111111111111","title":"Result",
             "abilities":{},"link_reach":"restricted","link_role":"reader","is_favorite":false,
             "depth":1,"numchild":0,"path":"0001","created_at":"2026-01-15T10:30:00Z",
             "updated_at":"2026-01-15T10:30:00Z"}]}
            """.utf8)
    }

    func testUnavailableSearchAndQuickAccessAndVersionsIssueNoRequestsAndRecover() async {
        workOffline(true)
        let model = search()
        let inline = home()
        let versions = VersionHistoryViewModel(client: client, documentID: documentID, availability: availability)
        model.query = "Roadmap"
        inline.searchQuery = "Roadmap"
        await model.search()
        await model.loadQuickAccess()
        await inline.search()
        await versions.load()
        XCTAssertNil(MockURLProtocol.lastRequest)
        XCTAssertFalse(model.isSearching)
        XCTAssertFalse(versions.isLoading)
        XCTAssertNil(model.errorKey)
        XCTAssertNil(inline.errorKey)
        XCTAssertNil(versions.errorKey)
        workOffline(false)
        let body = page
        MockURLProtocol.stubHandler = { request in
            .init(
                statusCode: 200, headers: [:],
                body: request.url!.path.contains("activity") ? Data("{\"activity\":[]}".utf8) : body, error: nil)
        }
        await model.search()
        await inline.search()
        await model.loadQuickAccess()
        await versions.load()
        XCTAssertEqual(model.results.map(\.title), ["Result"])
        XCTAssertEqual(inline.searchResults.map(\.title), ["Result"])
        XCTAssertEqual(model.quickAccess.map(\.title), ["Result"])
        XCTAssertFalse(model.isSearching)
    }

    func testPathFlapInvalidatesSearchResponseEvenAfterReconnect() async {
        let model = search()
        model.query = "Roadmap"
        let gate = MockURLProtocol.ResponseGate()
        let body = page
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: gate)
        }
        let task = Task { await model.search() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        await disconnect()
        await reconnect()
        gate.open()
        await task.value
        XCTAssertTrue(model.results.isEmpty)
        XCTAssertNil(model.errorKey)
        XCTAssertFalse(model.isSearching)
    }

    func testWorkOfflineFlapInvalidatesQuickAccessAndInlineAndVersionResponses() async {
        let quick = search()
        let inline = home()
        inline.searchQuery = "Roadmap"
        let versions = VersionHistoryViewModel(client: client, documentID: documentID, availability: availability)
        let body = page
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { request in
            let path = request.url!.path
            // Read before the history itself, so it is not one of the held answers.
            if path.hasSuffix("/config") {
                return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
            }
            return .init(
                statusCode: 200, headers: [:],
                body: path.contains("activity")
                    ? Data(#"{"activity":[{"from":1,"to":2,"by":null}]}"#.utf8) : body,
                error: nil, releasedBy: gate)
        }
        let a = Task { await quick.loadQuickAccess() }
        let b = Task { await inline.search() }
        let c = Task { await versions.load() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 3 }
        workOffline(true)
        workOffline(false)
        gate.open()
        await a.value
        await b.value
        await c.value
        XCTAssertTrue(quick.quickAccess.isEmpty)
        XCTAssertTrue(inline.searchResults.isEmpty)
        XCTAssertTrue(versions.versions.isEmpty)
        XCTAssertFalse(versions.isLoading)
    }

    func testOfflineShareDoesNotRemoveEditingOrOptionsActions() {
        XCTAssertEqual(editorToolbarActions(isEditing: false, isOffline: true), [.edit, .options])
        XCTAssertEqual(editorToolbarActions(isEditing: true, isOffline: true), [.done, .options])
        XCTAssertEqual(editorToolbarActions(isEditing: false, isOffline: false), [.edit, .share, .options])
    }
}
