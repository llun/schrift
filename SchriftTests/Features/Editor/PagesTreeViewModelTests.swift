import XCTest

@testable import Schrift
@testable import SchriftCore

/// The drawer's loading rules. The ones that matter are the destructive ones:
/// the children cache it writes is shared with the editor's own Subpages list,
/// so a level this view model invents or truncates outlives the drawer.
@MainActor
final class PagesTreeViewModelTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let rootID = UUID(uuidString: "1A1A1A1A-1A1A-4A1A-8A1A-1A1A1A1A1A1A")!
    private let childID = UUID(uuidString: "2B2B2B2B-2B2B-4B2B-8B2B-2B2B2B2B2B2B")!
    private let createdID = UUID(uuidString: "4D4D4D4D-4D4D-4D4D-8D4D-4D4D4D4D4D4D")!

    private var suiteName: String!
    private var defaults: UserDefaults!
    private var contentCacheDirectory: URL!

    override func setUp() async throws {
        try await super.setUp()
        suiteName = "PagesTreeViewModelTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        contentCacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PagesTreeViewModelTests-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: contentCacheDirectory)
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private func makeViewModel() -> (PagesTreeViewModel, DocumentChildrenCacheStore) {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let cache = DocumentChildrenCacheStore(userDefaults: defaults)
        return (PagesTreeViewModel(rootID: rootID, client: client, cache: cache, userDefaults: defaults), cache)
    }

    /// A drawer rooted at a document created **on this device**, with the coordinator wired.
    ///
    /// Every store shares this test's isolated suite — the draft store and the create store
    /// especially. A coordinator whose `createStore` falls back to `UserDefaults.standard`
    /// writes real records into the shared domain, and a later pass then issues a genuine
    /// `/users/me/` that escapes `MockURLProtocol` and stalls the run for a minute.
    private func makeLocalRootViewModel(signedInUserID: UUID? = UUID(), docs6Config: Bool = true) -> (
        viewModel: PagesTreeViewModel, coordinator: DocumentSaveCoordinator, root: Document,
        cache: DocumentChildrenCacheStore
    ) {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let cache = DocumentChildrenCacheStore(userDefaults: defaults)
        // Every store on this test's own suite — including the two the coordinator would
        // otherwise default onto `UserDefaults.standard` — so nothing here writes app-wide
        // storage. `createStore` is the one that must not be missed (a leaked record makes a
        // later pass issue a real `/users/me/` that escapes MockURLProtocol and stalls the run),
        // but a test has no business leaving the others behind either.
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: ReplicaStore(
                directory: contentCacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            contentCache: DocumentContentCacheStore(directory: contentCacheDirectory),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults), childrenCache: cache,
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        // A device that has talked to this Docs 6 server: the cached config is what gives a
        // local mint a collaboration org to seed its replica from.
        if docs6Config { coordinator.noteServerConfig(ServerConfig(releaseVersion: "6.0.0")) }
        let signedIn = SignedInUserStore(userDefaults: defaults)
        if let signedInUserID { signedIn.remember(signedInUserID) }
        let root = coordinator.createLocalDocument(
            title: "Root", parentID: nil, ownerUserID: signedInUserID ?? UUID())
        let viewModel = PagesTreeViewModel(
            rootID: root.id, client: client, cache: cache, userDefaults: defaults,
            saveCoordinator: coordinator, signedInUser: signedIn)
        return (viewModel, coordinator, root, cache)
    }

    private func document(_ id: UUID, title: String, numchild: Int = 0) -> Document {
        Document(
            id: id, title: title, excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: false,
            depth: 1, numchild: numchild, path: "0001",
            createdAt: Date(), updatedAt: Date(), userRole: nil, creator: nil)
    }

    nonisolated private static func documentFixture(id: UUID, title: String, numchild: Int = 0) -> String {
        """
        {
            "id": "\(id.uuidString.lowercased())",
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
            "numchild": \(numchild),
            "path": "0001",
            "updated_at": "2026-01-15T10:30:00Z",
            "user_role": "owner"
        }
        """
    }

    /// One `documents/{id}/tree/` node: the row `documentFixture` emits, plus its level.
    nonisolated private static func treeNode(
        id: UUID, title: String, numchild: Int = 0, children: [String] = []
    ) -> String {
        let row = documentFixture(id: id, title: title, numchild: numchild)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return String(row.dropLast()) + ",\"children\": [\(children.joined(separator: ","))]}"
    }

    nonisolated private static func listFixture(_ documents: [(UUID, String)]) -> Data {
        let results = documents.map { documentFixture(id: $0.0, title: $0.1) }.joined(separator: ",")
        return Data(
            """
            {"count": \(documents.count), "next": null, "previous": null, "results": [\(results)]}
            """.utf8)
    }

    // MARK: - Mac sidebar

    /// The sidebar has no root document: a list row's level is expanded and read through
    /// `rows(under:)`, and its arrow follows `numchild` or a level already loaded.
    func testASidebarListRowExpandsToItsSubpages() async {
        let (viewModel, _) = makeViewModel()
        let listRow = document(childID, title: "Meeting notes", numchild: 1)
        let leaf = document(createdID, title: "Ideas")
        let body = Self.listFixture([(createdID, "Attendees")])
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        XCTAssertTrue(viewModel.hasChildren(listRow))
        XCTAssertFalse(viewModel.hasChildren(leaf))
        XCTAssertTrue(viewModel.rows(under: childID).isEmpty, "nothing shows before the row is expanded")

        await viewModel.toggle(listRow)

        XCTAssertTrue(viewModel.isExpanded(childID))
        XCTAssertEqual(viewModel.rows(under: childID).map(\.document.title), ["Attendees"])
        XCTAssertEqual(viewModel.rows(under: childID).map(\.depth), [0])
        XCTAssertTrue(viewModel.rows.isEmpty, "the sentinel root lists nothing of its own")

        await viewModel.toggle(listRow)
        XCTAssertFalse(viewModel.isExpanded(childID))
    }

    /// The sidebar reloads a level after Add a subpage; a fetch already in flight predates the
    /// new page, so it must not be the last word, or the page never shows under its parent.
    func testAReloadDuringAFetchInFlightFetchesAgainWhenItLands() async {
        let (viewModel, _) = makeViewModel()
        let parent = document(childID, title: "Meeting notes", numchild: 1)
        let gate = MockURLProtocol.ResponseGate()
        let log = RequestRecorder()
        let before = Self.listFixture([])
        let after = Self.listFixture([(createdID, "Attendees")])
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return log.methods.count == 1
                ? .init(statusCode: 200, headers: [:], body: before, error: nil, releasedBy: gate)
                : .init(statusCode: 200, headers: [:], body: after, error: nil)
        }

        async let expand: Void = viewModel.toggle(parent)
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        await viewModel.reload(parentID: childID)
        gate.open()
        await expand

        XCTAssertEqual(log.methods.count, 2, "the level is fetched again once the stale fetch lands")
        XCTAssertEqual(viewModel.rows(under: childID).map(\.document.title), ["Attendees"])
    }

    /// A level fetched for the previous account is neither shown nor cached; it is fetched again
    /// for the account now signed in.
    func testALevelLandingAfterAnotherAccountSignedInIsFetchedAgain() async {
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(UUID())
        let cache = DocumentChildrenCacheStore(userDefaults: defaults)
        let viewModel = PagesTreeViewModel(
            rootID: rootID,
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            cache: cache, userDefaults: defaults, signedInUser: signedIn)
        let gate = MockURLProtocol.ResponseGate()
        let log = RequestRecorder()
        let previous = Self.listFixture([(createdID, "Previous account's page")])
        let current = Self.listFixture([(createdID, "This account's page")])
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return log.methods.count == 1
                ? .init(statusCode: 200, headers: [:], body: previous, error: nil, releasedBy: gate)
                : .init(statusCode: 200, headers: [:], body: current, error: nil)
        }

        let parent = document(childID, title: "Meeting notes", numchild: 1)
        async let expand: Void = viewModel.toggle(parent)
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        signedIn.clear()
        signedIn.remember(UUID())
        gate.open()
        await expand

        XCTAssertEqual(log.methods.count, 2)
        XCTAssertEqual(viewModel.rows(under: childID).map(\.document.title), ["This account's page"])
        XCTAssertEqual(cache.children(for: childID)?.map(\.title), ["This account's page"])
    }

    /// The stale answer is not installed, so a refetch that then fails says so instead of
    /// showing an expanded, empty level.
    func testAFailedRefetchAfterAStaleFetchShowsTheLoadError() async {
        let (viewModel, _) = makeViewModel()
        let parent = document(childID, title: "Meeting notes", numchild: 1)
        let gate = MockURLProtocol.ResponseGate()
        let log = RequestRecorder()
        let before = Self.listFixture([])
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return log.methods.count == 1
                ? .init(statusCode: 200, headers: [:], body: before, error: nil, releasedBy: gate)
                : .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        async let expand: Void = viewModel.toggle(parent)
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        await viewModel.reload(parentID: childID)
        gate.open()
        await expand

        XCTAssertNil(viewModel.children[childID], "the pre-create answer is discarded")
        XCTAssertEqual(viewModel.errorKey, .pages_error_load)
    }

    /// A stale fetch that fails while a refetch is queued must not collapse the level: the
    /// refetch, which can see the new page, decides.
    func testAStaleFetchThatFailsDoesNotCollapseALevelWithARefetchQueued() async {
        let (viewModel, _) = makeViewModel()
        let parent = document(childID, title: "Meeting notes", numchild: 1)
        let gate = MockURLProtocol.ResponseGate()
        let log = RequestRecorder()
        let after = Self.listFixture([(createdID, "Attendees")])
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return log.methods.count == 1
                ? .init(statusCode: 500, headers: [:], body: Data(), error: nil, releasedBy: gate)
                : .init(statusCode: 200, headers: [:], body: after, error: nil)
        }

        async let expand: Void = viewModel.toggle(parent)
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        await viewModel.reload(parentID: childID)
        gate.open()
        await expand

        XCTAssertTrue(viewModel.isExpanded(childID))
        XCTAssertEqual(viewModel.rows(under: childID).map(\.document.title), ["Attendees"])
        XCTAssertNil(viewModel.errorKey)
    }

    /// The Mac sidebar stays beside the editor, so a subpage renamed there must not keep its
    /// old title once the open document changes.
    func testReloadingExpandedLevelsPicksUpARename() async {
        let (viewModel, _) = makeViewModel()
        let parent = document(childID, title: "Meeting notes", numchild: 1)
        let untitled = Self.listFixture([(createdID, "Untitled")])
        let renamed = Self.listFixture([(createdID, "Attendees")])
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: untitled, error: nil) }
        await viewModel.toggle(parent)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: renamed, error: nil) }

        await viewModel.reloadExpanded()

        XCTAssertEqual(viewModel.rows(under: childID).map(\.document.title), ["Attendees"])
    }

    /// A link-access change made in the Share sheet reaches the Mac sidebar's subpage rows without
    /// another page being opened.
    func testTheSidebarTreeFollowsAChangeMadeElsewhere() async {
        let (_, coordinator, _, cache) = makeLocalRootViewModel()
        let tree = makeSidebarPageTree(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            saveCoordinator: coordinator, signedInUser: SignedInUserStore(userDefaults: defaults),
            availability: OnlineAvailability(userDefaults: defaults), cache: cache, userDefaults: defaults)
        let before = Self.listFixture([(createdID, "Notes")])
        let after = Self.listFixture([(createdID, "Notes, shared")])
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: before, error: nil) }
        await tree.toggle(document(childID, title: "Parent", numchild: 1))
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: after, error: nil) }

        coordinator.announceListsOutdatedByLandedSave()

        await waitUntil { tree.rows(under: childID).map(\.document.title) == ["Notes, shared"] }
    }

    /// A second save landing while the first one's pass is still fetching must not cancel it: the
    /// levels it had not reached would lose their fetch, or collapse.
    func testASecondLandedSaveLeavesTheRunningPassAlone() async {
        let (_, coordinator, _, cache) = makeLocalRootViewModel()
        let tree = makeSidebarPageTree(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            saveCoordinator: coordinator, signedInUser: SignedInUserStore(userDefaults: defaults),
            availability: OnlineAvailability(userDefaults: defaults), cache: cache, userDefaults: defaults)
        // Expanded while working offline: open, with nothing loaded.
        defaults.set(true, forKey: "schrift.workOffline")
        await tree.toggle(document(childID, title: "Parent", numchild: 1))
        defaults.set(false, forKey: "schrift.workOffline")
        let log = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        let listed = Self.listFixture([(createdID, "Notes")])
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: listed, error: nil, releasedBy: gate)
        }

        coordinator.announceListsOutdatedByLandedSave()
        await waitUntil { log.count(ofMethod: "GET") == 1 }
        coordinator.announceListsOutdatedByLandedSave()
        gate.open()

        await waitUntil { log.count(ofMethod: "GET") == 2 }
        await waitUntil { tree.rows(under: self.childID).map(\.document.title) == ["Notes"] }
        XCTAssertTrue(tree.expanded.contains(childID))
    }

    /// Signing out drops the tree: what is left of its pass must not go out for the next account.
    func testADroppedSidebarTreeStopsItsPass() async {
        let (_, coordinator, _, cache) = makeLocalRootViewModel()
        var tree: PagesTreeViewModel? = makeSidebarPageTree(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            saveCoordinator: coordinator, signedInUser: SignedInUserStore(userDefaults: defaults),
            availability: OnlineAvailability(userDefaults: defaults), cache: cache, userDefaults: defaults)
        let log = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        let empty = Self.listFixture([])
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: empty, error: nil) }
        await tree?.toggle(document(childID, title: "First", numchild: 1))
        await tree?.toggle(document(createdID, title: "Second", numchild: 1))
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: empty, error: nil, releasedBy: gate)
        }

        coordinator.announceListsOutdatedByLandedSave()
        await waitUntil { log.count(ofMethod: "GET") == 1 }
        weak let dropped = tree
        tree = nil
        gate.open()

        await waitUntil { dropped == nil }
        await waitAndConfirmNever { log.count(ofMethod: "GET") > 1 }
    }

    // MARK: - Offline

    /// "Work offline" means never touch the network, not "try anyway and fall
    /// back on the cache" — the same contract the document lists honour.
    func testWorkOfflineServesTheCacheAndIssuesNoRequest() async {
        defaults.set(true, forKey: "schrift.workOffline")
        let (viewModel, cache) = makeViewModel()
        cache.save([document(childID, title: "Cached page")], for: rootID)
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Self.listFixture([]), error: nil)
        }

        await viewModel.loadRoot()

        XCTAssertEqual(viewModel.rows.map(\.document.id), [childID], "the cached level still renders")
        XCTAssertEqual(log.methods.count, 0, "no request may be issued while working offline")
    }

    /// No list of this level was ever fetched for the drawer; the offline download named it.
    func testWorkOfflineShowsTheDownloadedPages() async {
        defaults.set(true, forKey: "schrift.workOffline")
        let (viewModel, coordinator, _) = makeServerRootViewModel()
        coordinator.contentCache.saveOfflineLibrary(offlineLibrary(root: rootID, child: childID))

        await viewModel.loadRoot()

        XCTAssertEqual(viewModel.rows.map(\.document.id), [childID])
    }

    func testAFailedFetchKeepsTheCachedLevelAndStaysSilent() async {
        let (viewModel, cache) = makeViewModel()
        cache.save([document(childID, title: "Cached page")], for: rootID)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.loadRoot()

        XCTAssertEqual(viewModel.rows.map(\.document.id), [childID])
        XCTAssertNil(viewModel.errorKey, "a cached level to fall back on is not an error the user must be shown")
    }

    // MARK: - Load failures

    /// Left expanded, a level that failed to load renders as a node with no
    /// children — indistinguishable from a leaf, and with no way to retry.
    func testAFailedFetchWithNoCacheCollapsesTheNodeAndReportsIt() async {
        let (viewModel, cache) = makeViewModel()
        let parent = document(childID, title: "Parent", numchild: 2)
        cache.save([parent], for: rootID)
        MockURLProtocol.stubHandler = { [childID] request in
            request.url?.path.contains(childID.uuidString.lowercased()) == true
                ? .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                : .init(statusCode: 200, headers: [:], body: Self.listFixture([]), error: nil)
        }

        await viewModel.toggle(parent)

        XCTAssertFalse(viewModel.expanded.contains(childID), "it collapses, so its arrow — the retry — comes back")
        XCTAssertEqual(viewModel.errorKey, .pages_error_load)
    }

    /// Closing the drawer cancels its fetch. That learned nothing about the level, so the next opening
    /// says nothing about it; the level still collapses, so its arrow comes back.
    func testALoadCancelledByClosingTheDrawerIsNotAnError() async {
        let (viewModel, cache) = makeViewModel()
        let parent = document(childID, title: "Parent", numchild: 2)
        cache.save([parent], for: rootID)
        MockURLProtocol.stubHandler = { [childID] request in
            request.url?.path.contains(childID.uuidString.lowercased()) == true
                ? .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.cancelled))
                : .init(statusCode: 200, headers: [:], body: Self.listFixture([]), error: nil)
        }

        let toggle = Task { await viewModel.toggle(parent) }
        toggle.cancel()
        await toggle.value

        XCTAssertNil(viewModel.errorKey, "a cancelled load is not a failed one")
        XCTAssertFalse(viewModel.expanded.contains(childID))
    }

    /// One shared error flag would let a success anywhere in the tree wipe a
    /// message about a level the user is still looking at.
    func testASuccessElsewhereDoesNotClearAnotherLevelsError() async {
        let (viewModel, cache) = makeViewModel()
        let parent = document(childID, title: "Broken", numchild: 1)
        cache.save([parent], for: rootID)
        MockURLProtocol.stubHandler = { [childID] request in
            if request.url?.path.contains(childID.uuidString.lowercased()) == true {
                return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
            }
            return .init(
                statusCode: 200, headers: [:],
                body: Self.listFixture([(childID, "Broken")]), error: nil)
        }
        await viewModel.toggle(parent)
        XCTAssertEqual(viewModel.errorKey, .pages_error_load)

        // A different level now loads cleanly.
        await viewModel.loadRoot()

        XCTAssertEqual(viewModel.errorKey, .pages_error_load, "the broken level is still broken")
    }

    // MARK: - Creating a page

    /// The cache is shared with the editor's Subpages list, so persisting a
    /// one-item level for a parent whose real children were never fetched hides
    /// them — in both places — until something else refetches.
    func testCreatingAPageDoesNotFabricateALevelThatWasNeverLoaded() async {
        let (viewModel, cache) = makeViewModel()
        MockURLProtocol.stubHandler = { [createdID] request in
            request.httpMethod == "POST"
                ? .init(
                    statusCode: 201, headers: [:],
                    body: Data(Self.documentFixture(id: createdID, title: "Untitled subpage").utf8), error: nil)
                : .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        let result = await viewModel.addPage(under: rootID)

        XCTAssertEqual(result?.id, createdID, "the page is still created, and handed back to navigate to")
        XCTAssertTrue(viewModel.rows.isEmpty, "an unknown level stays unknown rather than showing one invented row")
        XCTAssertNil(cache.children(for: rootID), "and nothing is written to the shared cache")
    }

    /// Home's row for the parent can still say it has no subpages: the delete question asks the coordinator too.
    func testCreatingAPageOnlineIsRememberedOnItsParent() async {
        let (viewModel, coordinator, _, _) = makeLocalRootViewModel()
        let parent = UUID()
        MockURLProtocol.stubHandler = { [createdID] _ in
            .init(
                statusCode: 201, headers: [:],
                body: Data(Self.documentFixture(id: createdID, title: "").utf8), error: nil)
        }
        XCTAssertFalse(coordinator.hasReceivedSubpages(parent))

        let created = await viewModel.addPage(under: parent)

        XCTAssertEqual(created?.id, createdID)
        XCTAssertTrue(coordinator.hasReceivedSubpages(parent))
    }

    /// A page the drawer creates has no title either: the lists read a blank one as the
    /// localized "Untitled", as Home's new document does.
    func testCreatingAPageSendsNoTitle() async throws {
        let (viewModel, _) = makeViewModel()
        MockURLProtocol.stubHandler = { [createdID] _ in
            .init(
                statusCode: 201, headers: [:], body: Data(Self.documentFixture(id: createdID, title: "").utf8),
                error: nil)
        }

        _ = await viewModel.addPage(under: rootID)

        let request = try XCTUnwrap(MockURLProtocol.lastRequest)
        XCTAssertEqual(request.httpMethod, "POST")
        let json = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(bodyData(from: request))) as? [String: Any])
        XCTAssertEqual(json["title"] as? String, "")
    }

    /// A page the server says is gone has no parent to file a child under. The footer hides
    /// the create there; this guard refuses a stray call before it can, offline, mint a local
    /// child naming the dead parent that the probe later re-roots as a stray root page.
    func testAddingAPageUnderAnUnavailableParentIsRefusedWithoutARequest() async {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { [createdID] request in
            log.record(request)
            return .init(
                statusCode: 201, headers: [:],
                body: Data(Self.documentFixture(id: createdID, title: "Untitled subpage").utf8), error: nil)
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let cache = DocumentChildrenCacheStore(userDefaults: defaults)
        var unavailable = true
        let viewModel = PagesTreeViewModel(
            rootID: rootID, client: client, cache: cache, userDefaults: defaults,
            isParentUnavailable: { _ in unavailable })

        let created = await viewModel.addPage(under: rootID)

        XCTAssertNil(created)
        XCTAssertEqual(log.count(ofMethod: "POST"), 0, "no page is created under a page the server no longer serves")
        XCTAssertEqual(viewModel.createErrorKey, .editor_unavailable)

        // The guard is the page's state, not a permanent refusal.
        unavailable = false
        let retried = await viewModel.addPage(under: rootID)

        XCTAssertEqual(retried?.id, createdID)
        XCTAssertEqual(log.count(ofMethod: "POST"), 1)
        XCTAssertNil(viewModel.createErrorKey)
    }

    /// A slow POST must not let repeated taps on "New page" mint a page each.
    func testASecondAddPageWhileOneIsInFlightIsRefusedWithoutARequest() async {
        let (viewModel, _) = makeViewModel()
        let log = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { [createdID] request in
            log.record(request)
            return .init(
                statusCode: 201, headers: [:],
                body: Data(Self.documentFixture(id: createdID, title: "Untitled subpage").utf8), error: nil,
                releasedBy: gate)
        }

        let first = Task { await viewModel.addPage(under: rootID) }
        await waitUntil { log.count(ofMethod: "POST") == 1 }
        XCTAssertTrue(viewModel.isAddingPage)

        let second = await viewModel.addPage(under: rootID)
        gate.open()
        let created = await first.value

        XCTAssertNil(second)
        XCTAssertEqual(created?.id, createdID)
        XCTAssertEqual(log.count(ofMethod: "POST"), 1)
        XCTAssertFalse(viewModel.isAddingPage)
    }

    func testCreatingAPageAppendsToALevelThatIsKnown() async {
        let (viewModel, cache) = makeViewModel()
        MockURLProtocol.stubHandler = { [childID, createdID] request in
            request.httpMethod == "POST"
                ? .init(
                    statusCode: 201, headers: [:],
                    body: Data(Self.documentFixture(id: createdID, title: "Untitled subpage").utf8), error: nil)
                : .init(
                    statusCode: 200, headers: [:],
                    body: Self.listFixture([(childID, "Existing")]), error: nil)
        }
        await viewModel.loadRoot()

        _ = await viewModel.addPage(under: rootID)

        XCTAssertEqual(viewModel.rows.map(\.document.id), [childID, createdID])
        XCTAssertEqual(cache.children(for: rootID)?.map(\.id), [childID, createdID])
    }

    /// A list fetch that started before the create carries a pre-create
    /// snapshot; letting it land would drop the page the user just made.
    ///
    /// The two orderings this needs are stated, not timed. The GET must be **in flight**
    /// before the create runs — that is what `waitUntil` pins, and it is also what proves
    /// the fetch captured its `mutations` stamp, since `load` reads that stamp on the main
    /// actor before it suspends. The snapshot must then land **after** the create resolved,
    /// which is the gate; `Stub(delay:)` could only bet an interval against the machine.
    ///
    /// Worth knowing what losing that bet costs *here*, because it is not a failure: with
    /// the GET delivered first the level is already known, the create appends to it, and
    /// the assertion still reads `[childID, createdID]` — so the test goes **vacuous**,
    /// passing green while guarding nothing. The visible half of the same slip is its
    /// sibling below, which is what actually went red on CI.
    func testAnInFlightFetchCannotDropAJustCreatedPage() async {
        let (viewModel, cache) = makeViewModel()
        cache.save([document(childID, title: "Existing")], for: rootID)
        let log = RequestRecorder()
        let staleSnapshot = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { [childID, createdID] request in
            log.record(request)
            if request.httpMethod == "POST" {
                return .init(
                    statusCode: 201, headers: [:],
                    body: Data(Self.documentFixture(id: createdID, title: "Untitled subpage").utf8), error: nil)
            }
            // The pre-create snapshot, held until the create has resolved.
            return .init(
                statusCode: 200, headers: [:], body: Self.listFixture([(childID, "Existing")]), error: nil,
                releasedBy: staleSnapshot)
        }

        async let slowLoad: Void = viewModel.loadRoot()
        await waitUntil { log.count(ofMethod: "GET") == 1 }
        _ = await viewModel.addPage(under: rootID)
        staleSnapshot.open()
        await slowLoad

        XCTAssertEqual(
            viewModel.rows.map(\.document.id), [childID, createdID],
            "the stale snapshot must not overwrite the level the create added to")
    }

    /// A create into a level that is still loading: the answer on its way predates the new page, so
    /// it is dropped and the level asked for again. A bump of the mutation stamp alone would drop it
    /// with nothing to follow, and the level would read as "No subpages yet".
    ///
    /// Gated for the same reason as its sibling above: the create must resolve into an
    /// **unknown** level, which is only true while the fetch is still held.
    func testACreateIntoALoadingLevelFetchesItAgain() async {
        let (viewModel, cache) = makeViewModel()
        let log = RequestRecorder()
        let coldSnapshot = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { [childID, createdID] request in
            log.record(request)
            if request.httpMethod == "POST" {
                return .init(
                    statusCode: 201, headers: [:],
                    body: Data(Self.documentFixture(id: createdID, title: "Untitled subpage").utf8), error: nil)
            }
            guard log.count(ofMethod: "POST") == 0 else {
                return .init(
                    statusCode: 200, headers: [:],
                    body: Self.listFixture([(childID, "From the server"), (createdID, "Untitled subpage")]), error: nil)
            }
            return .init(
                statusCode: 200, headers: [:], body: Self.listFixture([(childID, "From the server")]), error: nil,
                releasedBy: coldSnapshot)
        }

        // Nothing cached: this fetch is the only thing that can populate the level.
        async let coldLoad: Void = viewModel.loadRoot()
        await waitUntil { log.count(ofMethod: "GET") == 1 }
        _ = await viewModel.addPage(under: rootID)
        coldSnapshot.open()
        await coldLoad

        XCTAssertEqual(viewModel.rows.map(\.document.id), [childID, createdID], "the new page is in its level")
        XCTAssertEqual(cache.children(for: rootID)?.map(\.id), [childID, createdID])
    }

    /// The view model outlives the drawer (it is `@State` on the editor), so a
    /// failed create must not keep reporting itself over later openings that
    /// never tried to create anything.
    func testReopeningTheDrawerClearsAStaleCreateError() async {
        let (viewModel, _) = makeViewModel()
        MockURLProtocol.stubHandler = { [childID] request in
            request.httpMethod == "POST"
                ? .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                : .init(
                    statusCode: 200, headers: [:],
                    body: Self.listFixture([(childID, "Child")]), error: nil)
        }
        _ = await viewModel.addPage(under: rootID)
        XCTAssertEqual(viewModel.errorKey, .pages_error_create)

        // The drawer is opened again, which re-runs `loadRoot`.
        await viewModel.loadRoot()

        XCTAssertNil(viewModel.errorKey)
    }

    // MARK: - Duplicate work

    /// Gated like the three above, and the last `delay:`-as-ordering in this file — which
    /// matters because `docs/standards/testing.md` now holds this file up as the worked example of the rule.
    /// Its bet was much safer than theirs (the `waitUntil` on `loading` already pins the
    /// second call inside the first's flight, leaving only an actor hop before the response
    /// could land), but "safer" is not the standard the rule states.
    func testASecondExpandWhileOneIsInFlightDoesNotRefetch() async {
        let (viewModel, _) = makeViewModel()
        let log = RequestRecorder()
        let firstFetch = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { [childID] request in
            log.record(request)
            return .init(
                statusCode: 200, headers: [:], body: Self.listFixture([(childID, "Child")]), error: nil,
                releasedBy: firstFetch)
        }

        async let first: Void = viewModel.loadRoot()
        await waitUntil { viewModel.loading.contains(self.rootID) }
        async let second: Void = viewModel.loadRoot()
        // The second call has got past the level by the time it asks for the tree.
        await waitUntil { log.count(ofMethod: "GET", urlContaining: "/tree/") == 1 }
        firstFetch.open()
        await first
        await second

        XCTAssertEqual(
            log.count(ofMethod: "GET", urlContaining: "/children/"), 1, "the in-flight guard collapses the second call")
    }

    // MARK: - Pages under a document created on this device

    /// The drawer's root can be a document the server has never seen. Creating under it must
    /// issue nothing: the POST would address `documents/{local-uuid}/children/` and take a
    /// non-retryable 404, so the transport fallback could not catch it.
    func testAddingAPageUnderALocalRootMintsLocallyWithoutAnyRequest() async throws {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 404, headers: [:], body: Data(), error: nil)
        }
        let env = makeLocalRootViewModel()

        let minted = await env.viewModel.addPage(under: env.root.id)

        XCTAssertNotNil(minted)
        let created = try XCTUnwrap(minted)
        XCTAssertEqual(log.methods.count, 0)
        XCTAssertNil(env.viewModel.createErrorKey)
        XCTAssertEqual(
            env.coordinator.pendingCreateForTesting(localID: created.id)?.parentID, env.root.id)
        XCTAssertEqual(env.viewModel.rows.map(\.document.id), [created.id], "and it shows in the tree")
    }

    /// With no cached server config there is no collaboration org to
    /// seed a replica from, so the drawer asks the user to go online instead of minting a
    /// classic draft.
    func testAddingAPageUnderALocalRootAsksToGoOnlineWhenTheNativeEditorHasNoCachedConfig() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 404, headers: [:], body: Data(), error: nil)
        }
        let env = makeLocalRootViewModel(docs6Config: false)

        let created = await env.viewModel.addPage(under: env.root.id)

        XCTAssertNil(created)
        XCTAssertEqual(env.viewModel.createErrorKey, .create_needs_online)
        XCTAssertTrue(env.viewModel.rows.isEmpty, "nothing minted")
    }

    /// Online, so "go online" would be the wrong advice: with no saved server setup the
    /// retryable fallback keeps the create's own failure instead of minting.
    func testAddingAPageOnATransportErrorKeepsTheErrorWhenTheNativeEditorHasNoCachedConfig() async {
        let env = makeLocalRootViewModel(docs6Config: false)
        let syncedParent = UUID()
        let ownerUserID = env.coordinator.pendingCreateForTesting(localID: env.root.id)!.ownerUserID!
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(ownerUserID)
        let viewModel = PagesTreeViewModel(
            rootID: syncedParent, client: client, cache: env.cache, userDefaults: defaults,
            saveCoordinator: env.coordinator, signedInUser: signedIn)
        let before = env.coordinator.pendingCreatesVersion
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        let created = await viewModel.addPage(under: syncedParent)

        XCTAssertNil(created)
        XCTAssertEqual(viewModel.createErrorKey, .pages_error_create)
        XCTAssertEqual(env.coordinator.pendingCreatesVersion, before, "nothing minted")
    }

    /// The gap this closes: the row is merged in at **read** time, so it survives the view
    /// model being rebuilt — which is what happens every time the editor screen is recreated.
    func testALocalPageSurvivesAViewModelRecreation() async throws {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 404, headers: [:], body: Data(), error: nil) }
        let env = makeLocalRootViewModel()
        let minted = await env.viewModel.addPage(under: env.root.id)
        let created = try XCTUnwrap(minted)

        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let signedIn = SignedInUserStore(userDefaults: defaults)
        let rebuilt = PagesTreeViewModel(
            rootID: env.root.id, client: client, cache: env.cache, userDefaults: defaults,
            saveCoordinator: env.coordinator, signedInUser: signedIn)

        XCTAssertEqual(rebuilt.rows.map(\.document.id), [created.id])
    }

    /// And a *successful* level fetch, which replaces the level wholesale with an answer that
    /// cannot mention a document the server has never seen.
    func testALocalPageSurvivesALevelRefetch() async {
        let env = makeLocalRootViewModel()
        // A page created under a **synced** parent, since a local root is never fetched at all.
        let syncedParent = UUID()
        let local = env.coordinator.createLocalDocument(
            title: "Local", parentID: syncedParent,
            ownerUserID: env.coordinator.pendingCreateForTesting(
                localID: env.root.id)!.ownerUserID!)
        MockURLProtocol.stubHandler = { [childID] _ in
            .init(statusCode: 200, headers: [:], body: Self.listFixture([(childID, "From the server")]), error: nil)
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let signedIn = SignedInUserStore(userDefaults: defaults)
        let viewModel = PagesTreeViewModel(
            rootID: syncedParent, client: client, cache: env.cache, userDefaults: defaults,
            saveCoordinator: env.coordinator, signedInUser: signedIn)

        await viewModel.loadRoot()

        XCTAssertEqual(
            Set(viewModel.rows.map(\.document.id)), [childID, local.id],
            "the fetched level is the server's, and the local page is merged back on top")
        XCTAssertEqual(
            env.cache.children(for: syncedParent)?.map(\.id), [childID],
            "and the synthetic never reaches the shared cache")
    }

    /// The drawer's twin of the editor's stale-row bug. A page created offline under a
    /// **synced** parent — the transport-fallback shape — used to be appended into the loaded
    /// level, where nothing could take it back out: `mergedChildren` returns `children`
    /// untouched once the record dies, so deleting the page left its row in the tree pointing
    /// at an id no record names. It reaches the tree through the merge instead.
    func testDeletingAnOfflineFallbackPageRemovesItsDrawerRow() async throws {
        let env = makeLocalRootViewModel()
        let syncedParent = UUID()
        let ownerUserID = try XCTUnwrap(
            env.coordinator.pendingCreateForTesting(localID: env.root.id)?.ownerUserID)
        // A *known* level — the shape where the old code appended, and the only one where this
        // can fail. With an unknown level the append block declined anyway.
        MockURLProtocol.stubHandler = { [childID] _ in
            .init(statusCode: 200, headers: [:], body: Self.listFixture([(childID, "From the server")]), error: nil)
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(ownerUserID)
        let viewModel = PagesTreeViewModel(
            rootID: syncedParent, client: client, cache: env.cache, userDefaults: defaults,
            saveCoordinator: env.coordinator, signedInUser: signedIn)
        await viewModel.loadRoot()

        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        let minted = await viewModel.addPage(under: syncedParent)
        XCTAssertNotNil(minted)
        let created = try XCTUnwrap(minted)
        XCTAssertNil(viewModel.createErrorKey, "kept on the device, not reported")
        XCTAssertEqual(
            Set(viewModel.rows.map(\.document.id)), [childID, created.id],
            "precondition: the merge puts it in the tree")
        XCTAssertEqual(
            env.cache.children(for: syncedParent)?.map(\.id), [childID],
            "and the synthetic never reaches the shared cache")

        env.coordinator.discardPendingWork(documentID: created.id)

        XCTAssertEqual(
            viewModel.rows.map(\.document.id), [childID], "the row goes with the record")
    }

    /// **A page created on this device is the one row whose own dictionary says no to Move and
    /// Delete** — it claims only what the server would allow for an id it has never seen — while
    /// both work here. The rows therefore ask this, not their abilities.
    func testALocalPageIsReportedAsSuchAndAServerPageIsNot() async {
        let env = makeLocalRootViewModel()
        let localChild = env.coordinator.createLocalDocument(
            title: "Local child", parentID: env.root.id,
            ownerUserID: env.coordinator.pendingCreateForTesting(localID: env.root.id)!.ownerUserID!)
        XCTAssertTrue(env.viewModel.isLocalDocument(localChild))
        XCTAssertFalse(
            env.viewModel.isLocalDocument(document(childID, title: "From the server")),
            "a page the server serves is not local, however few abilities its row carries")
    }

    /// The drawer annotates too, so a page deleted from its own screen stops looking alive
    /// here — and taps into the undo instead of opening.
    func testAPageIsAnnotatedOnceItsDeletionIsQueued() async {
        let env = makeLocalRootViewModel()
        let owner = env.coordinator.pendingCreateForTesting(localID: env.root.id)!.ownerUserID!
        let page = document(UUID(), title: "Doomed")
        XCTAssertFalse(env.viewModel.isDeletePending(page))

        env.coordinator.recordPendingDelete(documentID: page.id, ownerUserID: owner)

        XCTAssertTrue(env.viewModel.isDeletePending(page))

        env.coordinator.cancelPendingDelete(documentID: page.id)
        XCTAssertFalse(env.viewModel.isDeletePending(page), "and the undo takes it off again")
    }

    /// The drawer is the fifth surface that strikes rows, so it owes the same drop when the
    /// deletion lands — and its hazard is the sharpest: this view model outlives the drawer,
    /// and a non-root level is refetched only when its node is toggled, so a reopened drawer
    /// would show the row again, **un-struck**, indefinitely.
    func testALandedDeletionTakesThePageOutOfTheTree() async {
        let env = makeLocalRootViewModel()
        let owner = env.coordinator.pendingCreateForTesting(localID: env.root.id)!.ownerUserID!
        let doomed = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
        MockURLProtocol.stubHandler = { [doomed] _ in
            .init(statusCode: 200, headers: [:], body: Self.listFixture([(doomed, "Doomed")]), error: nil)
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(owner)
        let syncedParent = UUID()
        let viewModel = PagesTreeViewModel(
            rootID: syncedParent, client: client, cache: env.cache, userDefaults: defaults,
            saveCoordinator: env.coordinator, signedInUser: signedIn)
        await viewModel.loadRoot()
        env.coordinator.recordPendingDelete(documentID: doomed, ownerUserID: owner)
        XCTAssertTrue(viewModel.isDeletePending(viewModel.rows[0].document), "precondition: struck through")

        env.coordinator.announceDocumentDeletedForTesting(doomed)

        XCTAssertEqual(viewModel.rows.map(\.document.id), [], "the row leaves rather than un-striking")

        // Restored from the trash while the tree stays on screen.
        env.coordinator.documentWasRestored(doomed)
        await waitUntil { !viewModel.rows.isEmpty }
        XCTAssertEqual(viewModel.rows.map(\.document.id), [doomed])
    }

    /// **The drop must survive a level being fetched for the first time**, which is the case
    /// the earlier conditional bump missed: `children[parent]` is nil, so the row is in the
    /// response and nowhere else yet. Without the bump the fetch lands after the deletion and
    /// writes the row back — into the shared cache too.
    ///
    /// The negative control is the second half: with the level *already* loaded and no fetch in
    /// flight, nothing is discarded and the fetched rows still apply.
    ///
    /// Gated for the same reason as the two create-vs-fetch tests above — the announcement must
    /// land **while** the first fetch is in flight, and this was the more fragile of the three:
    /// a 60 ms sleep against a 200 ms delay, with the announcement also depending on an
    /// unstructured `Task` having started. Lost, `load` writes `children[syncedParent]` and
    /// calls `cache.save`, so the cache assertion goes red — the visible-failure shape, like
    /// the sibling that went red on CI. The sleep also broke the rule this file's `waitUntil`
    /// helper exists to enforce: never sleep to wait for expected state.
    func testALandedDeletionSurvivesAFirstTimeLevelFetch() async {
        let env = makeLocalRootViewModel()
        let owner = env.coordinator.pendingCreateForTesting(localID: env.root.id)!.ownerUserID!
        let syncedParent = UUID(uuidString: "88888888-8888-4888-8888-888888888888")!
        let doomed = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
        let firstFetch = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { [doomed] _ in
            .init(
                statusCode: 200, headers: [:], body: Self.listFixture([(doomed, "Doomed")]), error: nil,
                releasedBy: firstFetch)
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(owner)
        let viewModel = PagesTreeViewModel(
            rootID: syncedParent, client: client, cache: env.cache, userDefaults: defaults,
            saveCoordinator: env.coordinator, signedInUser: signedIn)

        let fetching = Task { await viewModel.loadRoot() }
        // `loading` is inserted on the main actor immediately before the await, so this pins
        // the fetch as genuinely in flight — and with it the `mutations` stamp it captured.
        await waitUntil { viewModel.loading.contains(syncedParent) }
        env.coordinator.announceDocumentDeletedForTesting(doomed)
        firstFetch.open()
        await fetching.value

        XCTAssertEqual(viewModel.rows.map(\.document.id), [], "the stale first fetch is not applied")
        XCTAssertNil(env.cache.children(for: syncedParent), "and never reaches the shared cache")

        // Negative control: nothing announced, same fetch, and the level does load.
        MockURLProtocol.stubHandler = { [doomed] _ in
            .init(statusCode: 200, headers: [:], body: Self.listFixture([(doomed, "Doomed")]), error: nil)
        }
        let control = PagesTreeViewModel(
            rootID: syncedParent, client: client, cache: env.cache, userDefaults: defaults,
            saveCoordinator: env.coordinator, signedInUser: signedIn)
        await control.loadRoot()
        XCTAssertEqual(
            control.rows.map(\.document.id), [doomed],
            "so the assertion above is about the deletion, not about the fetch never working")
    }

    /// Without a coordinator the predicate answers false rather than trapping.
    func testAPageIsNeverAnnotatedWithoutACoordinator() {
        let (viewModel, _) = makeViewModel()

        XCTAssertFalse(viewModel.isDeletePending(document(UUID(), title: "Doc")))
    }

    /// A synthetic carries `numchild: 0` — it has no server bookkeeping at all — so without
    /// the loaded-level half of the rule a local page with local pages inside it draws as a
    /// leaf, with no way to open it.
    func testALocalPageWithItsOwnPagesGetsADisclosureAndExpandsWithoutAFetch() async throws {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 404, headers: [:], body: Data(), error: nil)
        }
        let env = makeLocalRootViewModel()
        let mintedPage = await env.viewModel.addPage(under: env.root.id)
        let page = try XCTUnwrap(mintedPage)
        let mintedNested = await env.viewModel.addPage(under: page.id)
        let nested = try XCTUnwrap(mintedNested)

        // Creating under a page expands it, so both are on screen already.
        XCTAssertEqual(env.viewModel.rows.map(\.document.id), [page.id, nested.id])
        XCTAssertEqual(env.viewModel.rows.map(\.depth), [0, 1])
        XCTAssertEqual(env.viewModel.rows.first?.hasChildren, true, "and it keeps its arrow when collapsed")

        await env.viewModel.toggle(page)
        XCTAssertEqual(env.viewModel.rows.map(\.document.id), [page.id], "collapsing hides what is inside it")

        await env.viewModel.toggle(page)

        XCTAssertEqual(env.viewModel.rows.map(\.document.id), [page.id, nested.id], "and expanding brings it back")
        XCTAssertEqual(log.methods.count, 0, "no level under a client-minted id is ever fetched")
        XCTAssertTrue(env.viewModel.failedLoads.isEmpty)
    }

    /// A level whose only children are this device's own gets the same silence a cached level
    /// gets. Collapsing it would hide a page the user created here — while an error about a
    /// level that is showing its contents is simply wrong. Reachable the ordinary way a
    /// sub-page is created at all: offline, under a synced document.
    func testAFailedFetchKeepsALevelWhoseOnlyChildrenAreLocal() async {
        let env = makeLocalRootViewModel()
        let syncedParent = UUID()
        let owner = env.coordinator.pendingCreateForTesting(localID: env.root.id)!.ownerUserID!
        let local = env.coordinator.createLocalDocument(
            title: "Local", parentID: syncedParent, ownerUserID: owner)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let signedIn = SignedInUserStore(userDefaults: defaults)
        let viewModel = PagesTreeViewModel(
            rootID: syncedParent, client: client, cache: env.cache, userDefaults: defaults,
            saveCoordinator: env.coordinator, signedInUser: signedIn)

        await viewModel.loadRoot()

        XCTAssertEqual(viewModel.rows.map(\.document.id), [local.id], "the local page still renders")
        XCTAssertNil(viewModel.errorKey, "and a level that is showing its contents is not an error")
        XCTAssertTrue(viewModel.failedLoads.isEmpty)
    }

    /// Offline, a page under a synced document is created here at once: no request that hangs first.
    func testAddingAPageOfflineSendsNothingAndCreatesItHere() async throws {
        let env = makeLocalRootViewModel()
        let owner = env.coordinator.pendingCreateForTesting(localID: env.root.id)!.ownerUserID!
        let syncedParent = UUID()
        let requests = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            requests.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(owner)
        defaults.set(true, forKey: "schrift.workOffline")
        let viewModel = PagesTreeViewModel(
            rootID: syncedParent,
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            cache: env.cache, userDefaults: defaults, saveCoordinator: env.coordinator, signedInUser: signedIn,
            availability: OnlineAvailability(userDefaults: defaults))

        let created = await viewModel.addPage(under: syncedParent)
        let page = try XCTUnwrap(created)

        XCTAssertEqual(env.coordinator.pendingCreateParentID(forLocalID: page.id), syncedParent)
        XCTAssertNil(viewModel.createErrorKey)
        XCTAssertEqual(requests.methods.count, 0)
    }

    /// Minting needs an account to attribute the record to; without one it would be listed by
    /// nothing and replayed by nothing.
    func testAddingAPageUnderALocalRootReportsWhenNoAccountIsKnown() async {
        let env = makeLocalRootViewModel(signedInUserID: nil)

        let created = await env.viewModel.addPage(under: env.root.id)

        XCTAssertNil(created)
        XCTAssertEqual(env.viewModel.createErrorKey, .pages_error_create)
    }

    // MARK: - Swipe-to-delete

    /// The row is dropped by the coordinator's announcement — `dropDeletedPage`, registered in
    /// `init` — not by `deletePage` reaching into `children`.
    func testDeletingAPageDropsItFromTheLevel() async {
        let env = makeLocalRootViewModel()
        let child = document(childID, title: "Child")
        env.cache.save([child], for: env.root.id)
        await env.viewModel.loadRoot()
        XCTAssertEqual(env.viewModel.children[env.root.id]?.map(\.id), [childID], "precondition")
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 204, headers: [:], body: Data(), error: nil) }

        await env.viewModel.deletePage(child)

        XCTAssertEqual(env.viewModel.children[env.root.id] ?? [], [])
        XCTAssertNil(env.viewModel.errorKey)
    }

    /// **The drawer's root is the document the drawer lives inside.** Deleting it from a
    /// gesture inside itself would tear down the presenter mid-interaction, so the root row
    /// carries no delete action and this is the backstop for that.
    /// **Asserting on the request count alone would be inert here**, and was: the fixture's
    /// root is a locally-created document, so with the guard removed `DocumentActions.delete`
    /// takes the pending-create branch, which by design issues no request — the DELETE count
    /// is zero either way. What actually differs is that the unguarded call *discards the
    /// root's create record and its draft*, i.e. destroys the open document's only copy. That
    /// is what this asserts.
    func testDeletingTheRootIsRefused() async {
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
        }
        let env = makeLocalRootViewModel()

        await env.viewModel.deletePage(env.root)

        XCTAssertEqual(log.count(ofMethod: "DELETE"), 0)
        XCTAssertTrue(
            env.coordinator.isPendingCreate(documentID: env.root.id),
            "the root's create record — the open document's only copy — must survive")
    }

    /// Reported through the drawer's own error surface, not the editor's — the drawer is
    /// covering the editor, so a message there would be invisible.
    func testAFailedPageDeleteReportsThroughTheDrawersOwnError() async {
        let env = makeLocalRootViewModel()
        let child = document(childID, title: "Child")
        env.cache.save([child], for: env.root.id)
        await env.viewModel.loadRoot()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }

        await env.viewModel.deletePage(child)

        XCTAssertEqual(env.viewModel.errorKey, .options_error_delete)
        XCTAssertEqual(env.viewModel.children[env.root.id]?.map(\.id), [childID], "the row stays")
    }

    /// Offline the deletion is queued, the row stays, and it strikes through.
    func testDeletingAPageOfflineQueuesItAndKeepsTheRow() async {
        let user = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let env = makeLocalRootViewModel(signedInUserID: user)
        let child = document(childID, title: "Child")
        env.cache.save([child], for: env.root.id)
        await env.viewModel.loadRoot()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        await env.viewModel.deletePage(child)

        XCTAssertEqual(env.viewModel.children[env.root.id]?.map(\.id), [childID])
        XCTAssertTrue(env.viewModel.isDeletePending(child))
        XCTAssertNil(env.viewModel.errorKey)
    }

    // MARK: - Landed moves

    /// A drawer rooted at an ordinary **server** document, with the coordinator wired so
    /// announcements reach it. `makeLocalRootViewModel`'s root is gated from fetching — a
    /// client-minted id would 404 — so no level ever loads under it.
    private func makeServerRootViewModel() -> (
        viewModel: PagesTreeViewModel, coordinator: DocumentSaveCoordinator,
        cache: DocumentChildrenCacheStore
    ) {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let cache = DocumentChildrenCacheStore(userDefaults: defaults)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: ReplicaStore(
                directory: contentCacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            contentCache: DocumentContentCacheStore(directory: contentCacheDirectory),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults,
                directory: contentCacheDirectory.appendingPathComponent("attachments")),
            listCache: DocumentCacheStore(userDefaults: defaults), childrenCache: cache,
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(UUID())
        let viewModel = PagesTreeViewModel(
            rootID: rootID, client: client, cache: cache, userDefaults: defaults,
            saveCoordinator: coordinator, signedInUser: signedIn)
        return (viewModel, coordinator, cache)
    }

    /// Seed the root level through the real loading path — `children` is `private(set)`, and
    /// going through the fetch is what the drawer actually does anyway.
    private func loadedRootLevel(
        _ viewModel: PagesTreeViewModel, children: [(UUID, String)]
    ) async {
        let body = Self.listFixture(children)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        await viewModel.loadRoot()
    }

    func testAMovedPageLeavesTheLevelItWasIn() async {
        let env = makeServerRootViewModel()
        await loadedRootLevel(env.viewModel, children: [(childID, "Child")])
        XCTAssertEqual(env.viewModel.children[rootID]?.map(\.id), [childID], "precondition")

        env.coordinator.announceDocumentMovedForTesting(
            DocumentMoveEvent(
                documentID: childID, row: document(childID, title: "Child"), newParentID: UUID()))

        XCTAssertEqual(env.viewModel.children[rootID], [])
    }

    func testAPageMovedIntoALoadedLevelJoinsIt() async {
        let env = makeServerRootViewModel()
        await loadedRootLevel(env.viewModel, children: [])
        XCTAssertEqual(env.viewModel.children[rootID], [], "precondition: fetched and empty")

        env.coordinator.announceDocumentMovedForTesting(
            DocumentMoveEvent(
                documentID: childID, row: document(childID, title: "Child"), newParentID: rootID))

        XCTAssertEqual(env.viewModel.children[rootID]?.map(\.id), [childID])
    }

    /// nil means "never fetched" and must stay that way — the coordinator has already written
    /// the shared cache, which is what the first expand seeds from.
    func testAPageMovedIntoAnUnloadedLevelDoesNotFabricateIt() async {
        let env = makeServerRootViewModel()
        let target = UUID()

        env.coordinator.announceDocumentMovedForTesting(
            DocumentMoveEvent(
                documentID: childID, row: document(childID, title: "Child"), newParentID: target))

        XCTAssertNil(env.viewModel.children[target])
        XCTAssertTrue(
            env.viewModel.hasChildren(document(target, title: "Target")),
            "a sidebar list row whose numchild predates the move still offers its arrow")
        XCTAssertTrue(
            env.viewModel.hasServerChildren(document(target, title: "Target")),
            "and deleting it says its subpages go too")
    }

    /// A move is not a deletion: the document still exists, so its own subtree and its
    /// expanded state are as valid as they were.
    func testAMovedPageKeepsItsOwnChildrenAndExpandedState() async {
        let env = makeServerRootViewModel()
        await loadedRootLevel(env.viewModel, children: [(childID, "Child")])
        let child = document(childID, title: "Child")
        let grandchildren = Self.listFixture([(createdID, "Grandchild")])
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: grandchildren, error: nil)
        }
        await env.viewModel.toggle(child)
        XCTAssertEqual(env.viewModel.children[childID]?.map(\.id), [createdID], "precondition")

        env.coordinator.announceDocumentMovedForTesting(
            DocumentMoveEvent(documentID: childID, row: child, newParentID: UUID()))

        XCTAssertEqual(
            env.viewModel.children[childID]?.map(\.id), [createdID], "its subtree moved with it")
        XCTAssertTrue(env.viewModel.expanded.contains(childID))
    }

    /// **Invariant 0b.** A level fetch issued before the move lands after it and still names
    /// the page; it must write neither the level nor the shared cache.
    func testALevelFetchInFlightWhenAMoveLandsCannotRestoreTheRow() async {
        let env = makeServerRootViewModel()
        let parent = document(UUID(uuidString: "3C3C3C3C-3C3C-4C3C-8C3C-3C3C3C3C3C3C")!, title: "Parent")
        let parentID = parent.id
        let childIDCopy = childID
        let gate = MockURLProtocol.ResponseGate()
        let body = Self.listFixture([(childID, "Child")])
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: gate)
        }

        let viewModel = env.viewModel
        async let load: Void = viewModel.toggle(parent)
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        env.coordinator.announceDocumentMovedForTesting(
            DocumentMoveEvent(
                documentID: childIDCopy, row: document(childIDCopy, title: "Child"),
                newParentID: UUID()))
        gate.open()
        await load

        XCTAssertNil(
            viewModel.children[parentID],
            "the fetch predates the move, so its answer is discarded rather than installed")
        XCTAssertNil(env.cache.children(for: parentID), "and it must not reach the shared cache")
    }

    // MARK: - The whole tree

    private static let grandparentID = UUID(uuidString: "51515151-5151-4151-8151-515151515151")!
    private static let ancestorID = UUID(uuidString: "52525252-5252-4252-8252-525252525252")!
    private static let siblingID = UUID(uuidString: "53535353-5353-4353-8353-535353535353")!
    private static let grandchildID = UUID(uuidString: "54545454-5454-4454-8454-545454545454")!

    /// The tree, as the server nests it: the highest ancestor, the chain down to the open page, and
    /// the siblings beside that chain. Every node on the path carries its whole level; a sibling
    /// carries an empty one whatever its `numchild` says.
    private static func wholeTreeFixture(openPageID: UUID, belowOpenPage: [String] = []) -> String {
        treeNode(
            id: grandparentID, title: "Team handbook", numchild: 2,
            children: [
                treeNode(
                    id: ancestorID, title: "Onboarding", numchild: 1,
                    children: [
                        treeNode(
                            id: openPageID, title: "Day one", numchild: belowOpenPage.count,
                            children: belowOpenPage)
                    ]),
                treeNode(id: siblingID, title: "Release notes", numchild: 3),
            ])
    }

    /// Serves the tree on `…/tree/` and `children` on any other level, the way the real pair splits.
    nonisolated private static func stubTree(
        _ tree: String,
        children: Data = Data(#"{"count": 0, "next": null, "previous": null, "results": []}"#.utf8),
        releasedBy gate: MockURLProtocol.ResponseGate? = nil, thenTree: String? = nil,
        log: RequestRecorder = RequestRecorder()
    ) -> @Sendable (URLRequest) -> MockURLProtocol.Stub {
        { request in
            log.record(request)
            if request.url?.absoluteString.hasSuffix("/tree/") == true {
                if let thenTree, log.count(ofMethod: "GET", urlContaining: "/tree/") > 1 {
                    return .init(statusCode: 200, headers: [:], body: Data(thenTree.utf8), error: nil)
                }
                return .init(
                    statusCode: 200, headers: [:], body: Data(tree.utf8), error: nil, releasedBy: gate)
            }
            return .init(statusCode: 200, headers: [:], body: children, error: nil)
        }
    }

    /// The drawer draws *around* the open page: the highest readable ancestor at the top, the chain
    /// down to the open page, and the siblings beside it — with every path level cached exactly as
    /// a fetch caches one, and no level invented for a node the answer carried empty.
    func testTheTreeInstallsTheAncestorsAndTheSiblings() async {
        let (viewModel, cache) = makeViewModel()
        let tree = Self.wholeTreeFixture(
            openPageID: rootID,
            belowOpenPage: [Self.treeNode(id: Self.grandchildID, title: "First steps")])
        MockURLProtocol.stubHandler = Self.stubTree(tree)

        await viewModel.loadRoot()

        XCTAssertTrue(viewModel.showsWholeTree)
        XCTAssertEqual(viewModel.ancestors.map(\.title), ["Team handbook", "Onboarding"])
        XCTAssertEqual(
            viewModel.rows.map(\.document.title),
            ["Team handbook", "Onboarding", "Day one", "First steps", "Release notes"])
        XCTAssertEqual(viewModel.rows.map(\.depth), [0, 1, 2, 3, 1])
        XCTAssertEqual(
            cache.children(for: Self.ancestorID)?.map(\.id), [rootID],
            "a level on the path is cached as a fetch caches it")
        XCTAssertEqual(
            cache.children(for: Self.grandparentID)?.map(\.id), [Self.ancestorID, Self.siblingID])
        XCTAssertNil(
            cache.children(for: Self.siblingID),
            "a node off the path arrives with an empty level, which means \"not loaded\"")
    }

    /// The open page is one row among them now, so it is what says which one it is: marked, on the
    /// path (so no Delete), and marked exactly once however many levels are below it.
    func testTheOpenPageIsMarkedAndOnThePath() async {
        let (viewModel, _) = makeViewModel()
        MockURLProtocol.stubHandler = Self.stubTree(Self.wholeTreeFixture(openPageID: rootID))

        await viewModel.loadRoot()

        let openRow = viewModel.rows.first { $0.document.id == rootID }
        XCTAssertEqual(openRow?.document.title, "Day one")
        XCTAssertEqual(openRow?.isExpanded, true, "and open, so its own subpages show beside it")
        XCTAssertEqual(viewModel.rows.filter { $0.document.id == rootID }.count, 1)
        XCTAssertTrue(viewModel.isOnPath(openRow!.document))
        XCTAssertTrue(
            viewModel.isOnPath(viewModel.ancestors[0]), "an ancestor is on the path too")
        XCTAssertFalse(
            viewModel.isOnPath(viewModel.rows.first { $0.document.id == Self.siblingID }!.document),
            "a sibling is an ordinary row")
    }

    /// An empty level on a sibling is "not loaded", not "has none": its arrow comes from
    /// `numchild`, and tapping it fetches that level like any other.
    func testASiblingCarriedWithoutItsLevelIsStillExpandable() async {
        let (viewModel, _) = makeViewModel()
        let tree = Self.wholeTreeFixture(openPageID: rootID)
        let siblingPath = Self.siblingID.uuidString.lowercased()
        let siblingLevel = Self.listFixture([(Self.grandchildID, "Changelog")])
        let emptyLevel = Self.listFixture([])
        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.hasSuffix("/tree/") == true {
                return .init(statusCode: 200, headers: [:], body: Data(tree.utf8), error: nil)
            }
            let level = request.url?.path.contains(siblingPath) == true ? siblingLevel : emptyLevel
            return .init(statusCode: 200, headers: [:], body: level, error: nil)
        }

        await viewModel.loadRoot()
        let siblingRow = viewModel.rows.first { $0.document.id == Self.siblingID }
        XCTAssertEqual(siblingRow?.hasChildren, true, "`numchild: 3` says so without fetching it")
        XCTAssertFalse(siblingRow?.isExpanded ?? true)

        await viewModel.toggle(siblingRow!.document)

        XCTAssertEqual(viewModel.rows.filter { $0.document.id == Self.grandchildID }.map(\.depth), [2])
    }

    /// No tree — an older server, a page the account cannot read, offline — is not an error and not
    /// a change: the drawer is exactly the drawer it was, rooted at the open page.
    func testAFailedTreeLeavesTheDrawerRootedAtTheOpenPage() async {
        let (viewModel, _) = makeViewModel()
        let level = Self.listFixture([(UUID(), "Under the open page")])
        MockURLProtocol.stubHandler = { request in
            request.url?.absoluteString.hasSuffix("/tree/") == true
                ? .init(statusCode: 404, headers: [:], body: Data(), error: nil)
                : .init(statusCode: 200, headers: [:], body: level, error: nil)
        }

        await viewModel.loadRoot()

        XCTAssertFalse(viewModel.showsWholeTree)
        XCTAssertTrue(viewModel.ancestors.isEmpty)
        XCTAssertEqual(viewModel.rows.map(\.document.title), ["Under the open page"])
        XCTAssertEqual(viewModel.rows.map(\.depth), [0], "rooted at the open page, as before")
        XCTAssertNil(viewModel.errorKey, "a tree that cannot answer says nothing")
    }

    /// A tree answer in flight describes a hierarchy that still holds the row: **invariant 0b**,
    /// one level up from the `listChildren` case. Installing it would put the deleted page back —
    /// and, since it also caches, durably.
    func testADeleteThatLandsDuringTheTreeFetchWins() async {
        let env = makeServerRootViewModel()
        let doomed = Self.grandchildID
        let gate = MockURLProtocol.ResponseGate()
        let tree = Self.wholeTreeFixture(
            openPageID: rootID, belowOpenPage: [Self.treeNode(id: doomed, title: "Doomed")])
        MockURLProtocol.stubHandler = Self.stubTree(
            tree, releasedBy: gate, thenTree: Self.wholeTreeFixture(openPageID: rootID))

        let loading = Task { await env.viewModel.loadRoot() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        env.coordinator.announceDocumentDeletedForTesting(doomed)
        gate.open()
        await loading.value

        XCTAssertTrue(env.viewModel.showsWholeTree, "asked again once the first answer was out of date")
        XCTAssertFalse(env.viewModel.rows.contains { $0.document.id == doomed }, "and the row is nowhere")
        XCTAssertNil(env.cache.children(for: doomed), "nor in the shared cache")
    }

    func testAMoveThatLandsDuringTheTreeFetchWins() async {
        let env = makeServerRootViewModel()
        let gate = MockURLProtocol.ResponseGate()
        let moved = Self.treeNode(id: rootID, title: "Day one")
        MockURLProtocol.stubHandler = Self.stubTree(
            Self.wholeTreeFixture(openPageID: rootID), releasedBy: gate, thenTree: moved)

        let loading = Task { await env.viewModel.loadRoot() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount > 0 }
        env.coordinator.announceDocumentMovedForTesting(
            DocumentMoveEvent(
                documentID: Self.ancestorID, row: nil, newParentID: UUID()))
        gate.open()
        await loading.value

        XCTAssertTrue(env.viewModel.ancestors.isEmpty, "the chain it described is not the one now")
        XCTAssertEqual(env.viewModel.rows.map(\.document.id), [rootID], "the one asked for again is")
    }

    /// An ancestor the user has collapsed is their choice: a later answer opens the path once, not
    /// again under them.
    func testACollapsedAncestorStaysCollapsedAfterAReload() async {
        let (viewModel, _) = makeViewModel()
        MockURLProtocol.stubHandler = Self.stubTree(Self.wholeTreeFixture(openPageID: rootID))

        await viewModel.loadRoot()
        let ancestor = viewModel.rows.first { $0.document.id == Self.ancestorID }!.document
        XCTAssertTrue(viewModel.isExpanded(Self.ancestorID), "open on the first install")

        await viewModel.toggle(ancestor)
        XCTAssertFalse(viewModel.isExpanded(Self.ancestorID))

        await viewModel.loadRoot()

        XCTAssertFalse(
            viewModel.isExpanded(Self.ancestorID), "the second answer does not re-open it")
        XCTAssertTrue(viewModel.isExpanded(Self.grandparentID))
    }

    /// The rows on the path carry no Delete, and the model refuses one asked anyway: this drawer is
    /// a gesture *inside* the open page, where a delete would take the presenter down.
    func testTheOpenPageAndItsAncestorsCannotBeDeleted() async {
        let log = RequestRecorder()
        let (viewModel, _) = makeViewModel()
        MockURLProtocol.stubHandler = Self.stubTree(Self.wholeTreeFixture(openPageID: rootID), log: log)

        await viewModel.loadRoot()
        let openRow = viewModel.rows.first { $0.document.id == rootID }!
        await viewModel.deletePage(openRow.document)
        await viewModel.deletePage(viewModel.ancestors[0])
        await viewModel.deletePage(viewModel.ancestors[1])

        XCTAssertEqual(log.count(ofMethod: "DELETE"), 0)
    }

    /// Production builds the drawer's subpage cache itself, bound to its client's server.
    func testTheDefaultChildrenCacheIsBoundToTheClientsServer() throws {
        let client = DocsAPIClient(
            baseURL: try XCTUnwrap(URL(string: "https://other.example.org/api/v1.0/")),
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })

        let viewModel = PagesTreeViewModel(rootID: rootID, client: client, userDefaults: defaults)

        XCTAssertEqual(viewModel.cache.serverOrigin, "https://other.example.org")
    }

    func testLoadRootLoadsAll45SubpagesAcrossPagesAndCachesThem() async {
        let (viewModel, cache) = makeViewModel()
        let pages: [Int: Data] = [
            1: documentPageFixture(Array(1...20), count: 45, hasNext: true),
            2: documentPageFixture(Array(21...40), count: 45, hasNext: true),
            3: documentPageFixture(Array(41...45), count: 45, hasNext: false),
        ]
        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.hasSuffix("/tree/") == true {
                return .init(statusCode: 404, headers: [:], body: Data(), error: nil)
            }
            let page = requestedPage(request) ?? 1
            return .init(statusCode: 200, headers: [:], body: pages[page] ?? Data(), error: nil)
        }

        await viewModel.loadRoot()

        XCTAssertEqual(viewModel.children[rootID]?.map { $0.title ?? "" }, pagedTitles(1...45))
        XCTAssertEqual(cache.children(for: rootID)?.map { $0.title ?? "" }, pagedTitles(1...45))
    }

    func testReloadFailureOnPage2KeepsOldLevelAndCache() async {
        let (viewModel, cache) = makeViewModel()
        let initial = documentPageFixture([1, 2], count: 2, hasNext: false)
        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.hasSuffix("/tree/") == true {
                return .init(statusCode: 404, headers: [:], body: Data(), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: initial, error: nil)
        }
        await viewModel.loadRoot()
        XCTAssertEqual(viewModel.children[rootID]?.map(\.title), ["Doc 1", "Doc 2"], "precondition")

        let page1 = documentPageFixture(Array(1...20), count: 45, hasNext: true)
        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.hasSuffix("/tree/") == true {
                return .init(statusCode: 404, headers: [:], body: Data(), error: nil)
            }
            if requestedPage(request) == nil {
                return .init(statusCode: 200, headers: [:], body: page1, error: nil)
            }
            return .init(statusCode: 503, headers: [:], body: Data(), error: nil)
        }

        await viewModel.reload(parentID: rootID)

        XCTAssertEqual(viewModel.children[rootID]?.map(\.title), ["Doc 1", "Doc 2"], "keeps previous rows")
        XCTAssertEqual(
            cache.children(for: rootID)?.map(\.title), ["Doc 1", "Doc 2"],
            "never caches a partial list")
        XCTAssertNil(viewModel.errorKey)
    }
}
