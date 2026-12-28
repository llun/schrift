import XCTest

@testable import Schrift
@testable import SchriftCore

/// What the destination picker offers, and what it sends.
@MainActor
final class MoveDocumentViewModelTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let ownerID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let rootID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let otherRootID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    private let subpageID = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!

    private var suiteNames: [String] = []
    private var cacheDirectories: [URL] = []

    override func tearDown() async throws {
        for name in suiteNames { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suiteNames.removeAll()
        for directory in cacheDirectories { try? FileManager.default.removeItem(at: directory) }
        cacheDirectories.removeAll()
        MockURLProtocol.reset()
        try await super.tearDown()
    }

    private struct Environment {
        let client: DocsAPIClient
        let coordinator: DocumentSaveCoordinator
        let defaults: UserDefaults
        let signedIn: SignedInUserStore
        let diagnostics: APIDiagnosticsLog
    }

    private func makeEnvironment() -> Environment {
        let diagnostics = APIDiagnosticsLog()
        let client = DocsAPIClient(
            baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] },
            onRequestFailure: { failure in diagnostics.record(failure) })
        let suiteName = "MoveDocumentViewModelTests.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MoveDocumentViewModelTests/\(UUID().uuidString)", isDirectory: true)
        cacheDirectories.append(cacheDirectory)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: ReplicaStore(
                directory: cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults, directory: cacheDirectory.appendingPathComponent("attachments")),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep,
            diagnostics: diagnostics)
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(ownerID)
        return Environment(
            client: client, coordinator: coordinator, defaults: defaults, signedIn: signedIn,
            diagnostics: diagnostics)
    }

    private func makeViewModel(
        _ env: Environment, documentID: UUID? = nil, row: Document? = nil, availability: OnlineAvailability? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { _ in }
    ) -> MoveDocumentViewModel {
        MoveDocumentViewModel(
            client: env.client, documentID: documentID ?? self.documentID, row: row,
            saveCoordinator: env.coordinator, signedInUser: env.signedIn, userDefaults: env.defaults,
            availability: availability, sleep: sleep)
    }

    private func document(id: UUID, title: String, depth: Int, numchild: Int = 0, path: String? = nil) -> Document {
        Document(
            id: id, title: title, excerpt: nil, abilities: DocumentAbilities(), linkReach: .restricted,
            linkRole: .reader, computedLinkReach: nil, computedLinkRole: nil, isFavorite: false,
            depth: depth, numchild: numchild, path: path ?? String(repeating: "0", count: 4 * depth),
            createdAt: Date(), updatedAt: Date(), userRole: .owner, creator: nil)
    }

    private nonisolated static func entry(
        id: UUID, title: String, depth: Int, abilities: String = "{}", numchild: Int = 0, path: String? = nil
    ) -> String {
        """
        {"id": "\(id.uuidString.lowercased())", "title": "\(title)", "abilities": \(abilities), \
        "link_reach": "restricted", "link_role": "reader", "is_favorite": false, "depth": \(depth), \
        "numchild": \(numchild), "path": "\(path ?? String(repeating: "0", count: 4 * depth))", \
        "created_at": "2026-08-01T10:00:00Z", "updated_at": "2026-08-01T10:00:00Z"}
        """
    }

    private nonisolated static func page(_ entries: [String]) -> Data {
        """
        {"count": \(entries.count), "next": null, "previous": null, "results": [\(entries.joined(separator: ","))]}
        """.data(using: .utf8)!
    }

    /// The list response the picker reads its candidates from.
    private func stubList(_ entries: [String], log: RequestRecorder? = nil) {
        let body = """
            {"count": \(entries.count), "next": null, "previous": null, "results": [\(entries.joined(separator: ","))]}
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = { request in
            log?.record(request)
            if request.url?.absoluteString.contains("/move/") == true {
                return .init(
                    statusCode: 200, headers: [:],
                    body: #"{"message": "Document moved successfully."}"#.data(using: .utf8)!, error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: body, error: nil)
        }
    }

    // MARK: - What is offered

    /// A paged list stub: page 1 is what a request naming no page asks for.
    private func stubPages(_ pages: [Int: (entries: [String], hasMore: Bool)], log: RequestRecorder? = nil) {
        MockURLProtocol.stubHandler = { request in
            log?.record(request)
            let page =
                request.url
                .flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?
                .queryItems?.first { $0.name == "page" }?.value.flatMap(Int.init) ?? 1
            let entries = pages[page]?.entries ?? []
            let next = pages[page]?.hasMore == true ? "\"next\": \"\"" : "\"next\": null"
            let body = """
                {"count": 40, \(next), "previous": null, "results": [\(entries.joined(separator: ","))]}
                """.data(using: .utf8)!
            return .init(statusCode: 200, headers: [:], body: body, error: nil)
        }
    }

    func testOnlyTopLevelDocumentsAreOfferedAsDestinations() async {
        stubList([
            Self.entry(id: rootID, title: "Root", depth: 1),
            Self.entry(id: subpageID, title: "Sub-page", depth: 2),
        ])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertEqual(
            viewModel.destinations.map(\.id), [rootID],
            "the root list is one level; a nested page is reached by opening its parent")
    }

    /// Filing a page under another is `childrenCreate` on the **target** — the ability Add a
    /// subpage and the drawer's New page read — so a page the server says cannot take a child is
    /// not a destination. A response that never names the ability keeps its page: silence there
    /// is not a refusal (the `{}` fixtures above pin that half).
    func testAPageThatCannotTakeAChildIsNotOfferedAsADestination() async {
        stubList([
            Self.entry(id: rootID, title: "Root", depth: 1, abilities: #"{"children_create": false}"#),
            Self.entry(id: otherRootID, title: "Other root", depth: 1, abilities: #"{"children_create": true}"#),
        ])
        let viewModel = makeViewModel(makeEnvironment())

        await viewModel.loadDestinations()

        XCTAssertEqual(
            viewModel.destinations.map(\.id), [otherRootID],
            "a page the server will not let this account file a child under cannot take the move")
    }

    /// The server holds more documents than one page: a root on page 2 is a destination the
    /// picker used to drop on the floor, so the end row asks for the next page.
    func testTheRootsOnTheNextPageAreOfferedAsTheListScrolls() async {
        let log = RequestRecorder()
        stubPages(
            [
                1: ([Self.entry(id: subpageID, title: "Sub-page", depth: 2)], true),
                2: ([Self.entry(id: otherRootID, title: "Other root", depth: 1)], false),
            ], log: log)
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))

        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.destinations.isEmpty, "page one holds no roots at all")
        XCTAssertEqual(viewModel.loadMoreState, .idle, "there is a next page to ask for")
        XCTAssertFalse(viewModel.isEmpty, "\"no destinations\" would be a lie while a page is unread")

        await viewModel.loadMoreDestinations()

        XCTAssertEqual(viewModel.destinations.map(\.id), [otherRootID])
        XCTAssertEqual(viewModel.loadMoreState, .hidden, "the last page ends the list")

        // Past the last page there is nothing to request.
        await viewModel.loadMoreDestinations()

        XCTAssertEqual(
            log.count(ofMethod: "GET") - log.count(ofMethod: "GET", urlContaining: documentID.uuidString.lowercased()),
            2, "two pages of the list, beside the one read of the page itself")
    }

    /// A page that fails leaves the rows and offers the same page again.
    func testAFailedPageCanBeTriedAgain() async {
        let first = Self.entry(id: rootID, title: "Root", depth: 1)
        stubPages([1: ([first], true)])
        let viewModel = makeViewModel(makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2))
        await viewModel.loadDestinations()

        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        await viewModel.loadMoreDestinations()
        XCTAssertEqual(viewModel.loadMoreState, .failed)
        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID])
        XCTAssertNil(viewModel.errorKey, "the end row says it, not the sheet")

        stubPages([2: ([Self.entry(id: otherRootID, title: "Other root", depth: 1)], false)])
        await viewModel.loadMoreDestinations()
        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID, otherRootID])
    }

    /// A page that lands after the list started again from its first page belongs to the list it
    /// replaced, so it is dropped rather than appended to the fresh rows.
    func testAPageInFlightWhenTheListStartsAgainIsDropped() async {
        let log = RequestRecorder()
        stubPages(
            [
                1: ([Self.entry(id: rootID, title: "Root", depth: 1)], true),
                2: ([Self.entry(id: otherRootID, title: "Other root", depth: 1)], false),
            ], log: log)
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))
        await viewModel.loadDestinations()

        let page = Task { await viewModel.loadMoreDestinations() }
        await viewModel.loadDestinations()
        await page.value

        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID], "the stale page is not appended")
    }

    func testTheDocumentBeingMovedIsNeverOfferedAsItsOwnDestination() async {
        stubList([
            Self.entry(id: documentID, title: "Itself", depth: 1),
            Self.entry(id: rootID, title: "Root", depth: 1),
        ])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID])
    }

    func testADocumentAwaitingDeletionIsNotOfferedAsADestination() async {
        stubList([
            Self.entry(id: rootID, title: "Root", depth: 1),
            Self.entry(id: otherRootID, title: "Doomed", depth: 1),
        ])
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: otherRootID, ownerUserID: ownerID)
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID])
    }

    /// A local document can be filed under another local one — the replay orders the two
    /// creates — so those are worth offering with no network at all.
    func testALocalDocumentIsOfferedTheOtherLocalRoots() async {
        stubList([])
        let env = makeEnvironment()
        let target = env.coordinator.createLocalDocument(
            title: "Local root", parentID: nil, ownerUserID: ownerID)
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: nil, ownerUserID: ownerID)
        let viewModel = makeViewModel(env, documentID: moving.id, row: moving)

        await viewModel.loadDestinations()

        XCTAssertEqual(viewModel.localDestinations.map(\.id), [target.id])
    }

    /// A server document filed under a client-minted id would POST to a route that 404s, so
    /// those destinations are never offered for one.
    func testAServerDocumentIsNeverOfferedALocalDestination() async {
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)])
        let env = makeEnvironment()
        _ = env.coordinator.createLocalDocument(title: "Local", parentID: nil, ownerUserID: ownerID)
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.localDestinations.isEmpty)
    }

    /// A row-carrying caller's own `depth` decides, and it must be *preferred* over anything
    /// the fetch says — the fetched page need not contain this document at all.
    func testARootWithItsOwnRowIsNotOfferedAMoveToTheTopLevelAfterALoad() async {
        // The fetch deliberately does not list the document, so `resolvedDepth` stays nil and
        // only the row's depth can answer.
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Root", depth: 1))

        await viewModel.loadDestinations()

        XCTAssertFalse(viewModel.offersHome)
    }

    func testTheTopLevelIsWithheldBeforeAnyLoadHasFinished() {
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Sub-page", depth: 2))

        XCTAssertFalse(viewModel.offersHome, "there is no root to name yet")
    }

    func testASubPageIsOfferedAMoveToTheTopLevelOnceARootHasBeenFetched() async {
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Sub-page", depth: 2))

        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.offersHome)
    }

    /// A caller with an id but no row — the editor's Options sheet — gets the affordance once
    /// there is a root to name: a root filed beside another root is a harmless no-op if it
    /// turns out not to have been needed.
    func testACallerWithNoRowIsOfferedTheTopLevelOnceARootHasBeenFetched() async {
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.offersHome)
    }

    /// The Options sheet holds an id, not a row, so its depth can only come from the fetch —
    /// without which it would go on offering a root document a move to where it already is.
    func testAnOptionsSheetCallerLearnsFromTheFetchThatItIsAlreadyAtTheTopLevel() async {
        stubList([
            Self.entry(id: documentID, title: "Itself", depth: 1),
            Self.entry(id: rootID, title: "Root", depth: 1),
        ])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertFalse(viewModel.offersHome)
    }

    func testAnOptionsSheetCallerOnASubPageIsStillOfferedTheTopLevel() async {
        stubList([
            Self.entry(id: documentID, title: "Itself", depth: 2),
            Self.entry(id: rootID, title: "Root", depth: 1),
        ])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.offersHome)
    }

    /// **A server document is promoted by being filed beside a root**, so with none fetched
    /// the row could only ever produce the generic move error. Reachable through Work Offline,
    /// a failed load, or a first page that happens to hold no roots.
    func testTheTopLevelIsWithheldFromAServerDocumentWhenNoRootWasFetched() async {
        stubList([])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))

        await viewModel.loadDestinations()

        XCTAssertFalse(viewModel.offersHome)
    }

    /// A local document needs no target, so Work Offline still offers it the top level.
    func testALocalDocumentIsStillOfferedTheTopLevelWithNoNetwork() async {
        let env = makeEnvironment()
        env.defaults.set(true, forKey: "schrift.workOffline")
        let parent = env.coordinator.createLocalDocument(
            title: "Parent", parentID: nil, ownerUserID: ownerID)
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: parent.id, ownerUserID: ownerID)
        let viewModel = makeViewModel(env, documentID: moving.id, row: moving)

        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.offersHome)
    }

    /// The body renders before `.task` runs, so an `isLoading`-only gate would flash the empty
    /// state on every open; and a failed load already says why, so saying "no destinations"
    /// underneath it would state a second, contradictory reason.
    func testTheEmptyStateWaitsForALoadAndDefersToAnError() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Root", depth: 1))
        XCTAssertFalse(viewModel.isEmpty, "nothing has loaded yet")

        await viewModel.loadDestinations()

        XCTAssertEqual(viewModel.errorKey, .move_error_load)
        XCTAssertFalse(viewModel.isEmpty, "the error is the reason; two would contradict")
    }

    func testALocalDocumentAtTheTopLevelIsNotOfferedAMoveThere() {
        let env = makeEnvironment()
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: nil, ownerUserID: ownerID)

        XCTAssertFalse(makeViewModel(env, documentID: moving.id, row: moving).offersHome)
    }

    func testALocalSubPageIsOfferedAMoveToTheTopLevel() {
        let env = makeEnvironment()
        let parent = env.coordinator.createLocalDocument(
            title: "Parent", parentID: nil, ownerUserID: ownerID)
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: parent.id, ownerUserID: ownerID)

        XCTAssertTrue(makeViewModel(env, documentID: moving.id, row: moving).offersHome)
    }

    // MARK: - What is sent

    func testMovingUnderADestinationSendsTheChildPosition() async throws {
        let log = RequestRecorder()
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)], log: log)
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))
        await viewModel.loadDestinations()

        await viewModel.move(under: try XCTUnwrap(viewModel.destinations.first))

        XCTAssertTrue(viewModel.didMove)
        XCTAssertNil(viewModel.errorKey)
        let body = MockURLProtocol.lastRequest.flatMap(bodyData(from:))
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        XCTAssertEqual(json?["position"], "last-child")
        XCTAssertEqual(json?["target_document_id"], rootID.uuidString.lowercased())
    }

    func testMovingToTheTopLevelTargetsAFetchedRootWithTheSiblingPosition() async {
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))
        await viewModel.loadDestinations()

        await viewModel.moveToHome()

        XCTAssertTrue(viewModel.didMove)
        let body = MockURLProtocol.lastRequest.flatMap(bodyData(from:))
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        XCTAssertEqual(json?["position"], "last-sibling")
        XCTAssertEqual(json?["target_document_id"], rootID.uuidString.lowercased())
    }

    /// Promotion needs a root to sit beside; with none fetched there is no request to make.
    func testAServerDocumentCannotBePromotedWithNoRootToSitBeside() async {
        let log = RequestRecorder()
        stubList([], log: log)
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))
        await viewModel.loadDestinations()

        await viewModel.moveToHome()

        XCTAssertFalse(viewModel.didMove)
        XCTAssertEqual(viewModel.errorKey, .move_error)
        XCTAssertEqual(log.count(ofMethod: "POST"), 0)
    }

    func testALocalDocumentIsPromotedWithNoRequestAtAll() async {
        let log = RequestRecorder()
        stubList([], log: log)
        let env = makeEnvironment()
        let parent = env.coordinator.createLocalDocument(
            title: "Parent", parentID: nil, ownerUserID: ownerID)
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: parent.id, ownerUserID: ownerID)
        let viewModel = makeViewModel(env, documentID: moving.id, row: moving)

        await viewModel.moveToHome()

        XCTAssertTrue(viewModel.didMove)
        XCTAssertEqual(log.count(ofMethod: "POST"), 0)
    }

    func testARejectedMoveReportsTheErrorAndLeavesTheSheetOpen() async throws {
        let listBody = """
            {"count": 1, "next": null, "previous": null, "results": [\(Self.entry(id: rootID, title: "Root", depth: 1))]}
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = { request in
            // `URL.path` drops a trailing slash, so a `hasSuffix("/move/")` test never
            // matches — match the absolute string instead.
            if request.url?.absoluteString.contains("/move/") == true {
                return .init(statusCode: 400, headers: [:], body: Data(), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: listBody, error: nil)
        }
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))
        await viewModel.loadDestinations()

        await viewModel.move(under: try XCTUnwrap(viewModel.destinations.first))

        XCTAssertFalse(viewModel.didMove, "the sheet stays up so another destination can be picked")
        XCTAssertEqual(viewModel.errorKey, .move_error)
        XCTAssertNil(viewModel.errorDetail, "an empty body carries no reason to quote")
    }

    /// When the server refuses a move and says why (400 `target_document_id` or 403 `detail`),
    /// `errorDetail` carries that plain text alongside `.move_error`; a body without a structured
    /// reason (empty, unknown JSON, HTML) leaves `errorDetail` nil so raw JSON or HTML never
    /// reaches the sheet.
    func testARefusedMoveShowsTheServersReasonFor400And403AndHidesBodiesWithNoReason() async throws {
        let listBody = """
            {"count": 1, "next": null, "previous": null, "results": [\(Self.entry(id: rootID, title: "Root", depth: 1))]}
            """.data(using: .utf8)!
        let cases: [(status: Int, body: String, expected: String?)] = [
            (
                400, #"{"target_document_id": "You must be an administrator of the target document."}"#,
                "You must be an administrator of the target document."
            ),
            (
                400, #"{"target_document_id": ["Target document cannot be a descendant."]}"#,
                "Target document cannot be a descendant."
            ),
            (
                403, #"{"detail": "You do not have permission to perform this action."}"#,
                "You do not have permission to perform this action."
            ),
            (400, "{}", nil),
            (400, #"{"code": "invalid"}"#, nil),
            (403, "<html><body>403 Forbidden</body></html>", nil),
            (500, #"{"detail": "Server error"}"#, nil),
        ]

        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))
        for item in cases {
            MockURLProtocol.stubHandler = { request in
                if request.url?.absoluteString.contains("/move/") == true {
                    return .init(statusCode: item.status, headers: [:], body: Data(item.body.utf8), error: nil)
                }
                return .init(statusCode: 200, headers: [:], body: listBody, error: nil)
            }
            await viewModel.loadDestinations()
            XCTAssertNil(viewModel.errorDetail, "reloading clears any prior refusal detail")
            await viewModel.move(under: try XCTUnwrap(viewModel.destinations.first))

            XCTAssertFalse(viewModel.didMove)
            XCTAssertEqual(viewModel.errorKey, .move_error)
            XCTAssertEqual(viewModel.errorDetail, item.expected, "\(item.status) \(item.body)")
        }
    }

    /// **The destination list is a snapshot.** While the sheet is up, a sync pass can POST a
    /// local destination, migrate it and remove its record — after which its id names nothing
    /// anywhere. Accepting it would file the document under a dead id, and the replay would
    /// then 404, probe, 404 again, and silently re-root it while the user had been told the
    /// move landed.
    func testALocalDestinationThatHasSinceSyncedIsRefusedRatherThanFiledUnderADeadID() async {
        stubList([])
        let env = makeEnvironment()
        let target = env.coordinator.createLocalDocument(
            title: "Target", parentID: nil, ownerUserID: ownerID)
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: nil, ownerUserID: ownerID)
        let viewModel = makeViewModel(env, documentID: moving.id, row: moving)
        await viewModel.loadDestinations()
        XCTAssertEqual(viewModel.localDestinations.map(\.id), [target.id], "precondition")

        // The destination migrates while the sheet is open: its record goes with it.
        env.coordinator.discardPendingWork(documentID: target.id)

        await viewModel.move(under: target)

        XCTAssertFalse(viewModel.didMove)
        XCTAssertEqual(viewModel.errorKey, .move_error)
        XCTAssertNil(
            env.coordinator.pendingCreateParentID(forLocalID: moving.id),
            "and nothing was filed under the dead id")
        XCTAssertTrue(viewModel.localDestinations.isEmpty, "the list is refreshed with what is left")
    }

    // MARK: - Loading

    func testAFailedFetchWithNothingElseToOfferReportsTheLoadError() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        let env = makeEnvironment()
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertEqual(viewModel.errorKey, .move_error_load)
    }

    /// The cached-data silence rule: a local document still has somewhere to go, so a failed
    /// fetch is not worth an error over.
    func testAFailedFetchStaysSilentWhenLocalDestinationsRemain() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        let env = makeEnvironment()
        _ = env.coordinator.createLocalDocument(title: "Local root", parentID: nil, ownerUserID: ownerID)
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: nil, ownerUserID: ownerID)
        let viewModel = makeViewModel(env, documentID: moving.id, row: moving)

        await viewModel.loadDestinations()

        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.localDestinations.isEmpty)
    }

    /// The accept half of the stale-destination gate: a local destination that is *still*
    /// local must go through, or the guard would refuse every local move.
    func testAStillLocalDestinationIsAccepted() async throws {
        let log = RequestRecorder()
        stubList([], log: log)
        let env = makeEnvironment()
        let target = env.coordinator.createLocalDocument(
            title: "Target", parentID: nil, ownerUserID: ownerID)
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: nil, ownerUserID: ownerID)
        let viewModel = makeViewModel(env, documentID: moving.id, row: moving)
        await viewModel.loadDestinations()

        await viewModel.move(under: try XCTUnwrap(viewModel.localDestinations.first))

        XCTAssertTrue(viewModel.didMove)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(env.coordinator.pendingCreateParentID(forLocalID: moving.id), target.id)
        XCTAssertEqual(log.count(ofMethod: "POST"), 0)
    }

    /// A checkpointed record is a **server** document as far as moving goes — the sheet used
    /// to call it local, after which every row in the picker failed.
    func testACheckpointedDocumentIsOfferedServerDestinationsNotLocalOnes() async {
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)])
        let env = makeEnvironment()
        _ = env.coordinator.createLocalDocument(title: "Another local", parentID: nil, ownerUserID: ownerID)
        let moving = env.coordinator.createLocalDocument(
            title: "Moving", parentID: nil, ownerUserID: ownerID)
        var record = env.coordinator.pendingCreateForTesting(localID: moving.id)!
        record.syncedServerID = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
        env.coordinator.savePendingCreateForTesting(record)
        let viewModel = makeViewModel(env, documentID: moving.id, row: moving)

        await viewModel.loadDestinations()

        XCTAssertFalse(viewModel.isLocalDocument)
        XCTAssertTrue(viewModel.localDestinations.isEmpty, "a server move cannot name a local parent")
        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID])
    }

    func testALoadThatFindsNowhereToPutTheDocumentShowsTheEmptyState() async {
        stubList([])
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Root", depth: 1))

        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.isEmpty)
    }

    /// The model outlives its sheet on the Options route, so a landed move must not leave
    /// `didMove` set for a later attempt to report as its own.
    func testAFailedAttemptAfterASuccessfulOneDoesNotStillReportSuccess() async throws {
        let listBody = """
            {"count": 1, "next": null, "previous": null, "results": [\(Self.entry(id: rootID, title: "Root", depth: 1))]}
            """.data(using: .utf8)!
        nonisolated(unsafe) var moveCalls = 0
        MockURLProtocol.stubHandler = { request in
            guard request.url?.absoluteString.contains("/move/") == true else {
                return .init(statusCode: 200, headers: [:], body: listBody, error: nil)
            }
            moveCalls += 1
            return moveCalls == 1
                ? .init(
                    statusCode: 200, headers: [:],
                    body: #"{"message": "Document moved successfully."}"#.data(using: .utf8)!, error: nil)
                : .init(statusCode: 400, headers: [:], body: Data(), error: nil)
        }
        let env = makeEnvironment()
        let viewModel = makeViewModel(env, row: document(id: documentID, title: "Moving", depth: 2))
        await viewModel.loadDestinations()
        await viewModel.move(under: try XCTUnwrap(viewModel.destinations.first))
        XCTAssertTrue(viewModel.didMove, "precondition")

        await viewModel.move(under: try XCTUnwrap(viewModel.destinations.first))

        XCTAssertFalse(viewModel.didMove, "the second attempt failed and must say so")
        XCTAssertEqual(viewModel.errorKey, .move_error)
    }

    /// Work Offline is a no-network contract on every read path — the same early return the
    /// three list view models make.
    func testWorkOfflineNeverReachesTheNetwork() async {
        let log = RequestRecorder()
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)], log: log)
        let env = makeEnvironment()
        env.defaults.set(true, forKey: "schrift.workOffline")
        let viewModel = makeViewModel(env)

        await viewModel.loadDestinations()

        XCTAssertEqual(log.count(ofMethod: "GET"), 0)
        XCTAssertTrue(viewModel.destinations.isEmpty)
        XCTAssertEqual(viewModel.errorKey, .move_offline_explanation, "it says why, not that nothing exists")
        XCTAssertFalse(viewModel.isEmpty)
    }

    /// With no connection the sheet says so at once, as under Work Offline, instead of asking and failing.
    func testNoConnectionNeverReachesTheNetwork() async {
        let log = RequestRecorder()
        stubList([Self.entry(id: rootID, title: "Root", depth: 1)], log: log)
        let env = makeEnvironment()
        let connectivity = ConnectivityMonitor(
            monitoring: NetworkPathMonitoring { update in
                update(false)
                return {}
            })
        await waitUntil { !connectivity.isReachable }
        let availability = OnlineAvailability(connectivity: connectivity, userDefaults: env.defaults)
        XCTAssertTrue(availability.isOffline, "precondition")
        let viewModel = makeViewModel(env, availability: availability)

        await viewModel.loadDestinations()

        XCTAssertEqual(log.count(ofMethod: "GET"), 0)
        XCTAssertEqual(viewModel.errorKey, .move_offline_explanation)
    }

    /// A failed load is no error for a local subpage that can still go to the top level.
    func testAFailedLoadIsSilentWhileHomeIsOffered() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let env = makeEnvironment()
        let moving = env.coordinator.createLocalDocument(title: "Moving", parentID: rootID, ownerUserID: ownerID)
        let viewModel = makeViewModel(env, documentID: moving.id, row: moving)

        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.offersHome)
        XCTAssertNil(viewModel.errorKey)
    }

    // MARK: - Any depth

    /// List, children and search, routed by the URL. A children or search failure is a 500.
    private func stubMoveSheet(
        list: [String],
        children: [UUID: [String]] = [:],
        searches: [String: [String]] = [:],
        documentBody: String? = nil,
        failChildren: Bool = false,
        failSearch: Bool = false,
        log: RequestRecorder? = nil
    ) {
        let childRows = Dictionary(
            uniqueKeysWithValues: children.map { ($0.key.uuidString.lowercased(), $0.value) })
        MockURLProtocol.stubHandler = { request in
            log?.record(request)
            let url = request.url?.absoluteString ?? ""
            if url.contains("/move/") {
                let body = #"{"message": "Document moved successfully."}"#.data(using: .utf8)!
                return .init(statusCode: 200, headers: [:], body: body, error: nil)
            }
            if url.contains("/children/") {
                guard !failChildren else {
                    return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                }
                let rows = childRows.first { url.contains($0.key) }?.value ?? []
                return .init(statusCode: 200, headers: [:], body: Self.page(rows), error: nil)
            }
            if url.contains("/search/") {
                guard !failSearch else {
                    return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
                }
                let rows = searches.first { url.contains("q=\($0.key)") }?.value ?? []
                return .init(statusCode: 200, headers: [:], body: Self.page(rows), error: nil)
            }
            if let documentBody, !url.hasSuffix("/documents/"), !url.contains("page=") {
                return .init(statusCode: 200, headers: [:], body: Data(documentBody.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: Self.page(list), error: nil)
        }
    }

    func testUnfoldingAPageLoadsItsChildrenOnceAndIndentsThem() async throws {
        let log = RequestRecorder()
        let root = Self.entry(id: rootID, title: "Root", depth: 1, numchild: 1, path: "0001")
        let child = Self.entry(id: subpageID, title: "Child", depth: 2, path: "00010001")
        stubMoveSheet(list: [root], children: [rootID: [child]], log: log)
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0009"))
        await viewModel.loadDestinations()

        let rootRow = try XCTUnwrap(viewModel.treeRows.first)
        XCTAssertEqual(rootRow.depth, 0)
        XCTAssertTrue(rootRow.hasChildren)

        await viewModel.toggle(rootRow.document)

        XCTAssertEqual(viewModel.treeRows.map(\.depth), [0, 1])
        XCTAssertEqual(viewModel.treeRows.map(\.document.id), [rootID, subpageID])
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/children/"), 1)

        await viewModel.toggle(rootRow.document)
        await viewModel.toggle(rootRow.document)

        XCTAssertEqual(viewModel.treeRows.map(\.document.id), [rootID, subpageID])
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/children/"), 1, "the level is cached")
    }

    /// A level that lands after the root list was loaded again belongs to the list it replaced.
    func testALevelInFlightWhenTheListStartsAgainIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let root = Self.entry(id: rootID, title: "Root", depth: 1, numchild: 1, path: "0001")
        let child = Self.entry(id: subpageID, title: "Child", depth: 2, path: "00010001")
        let childPage = Self.page([child])
        let roots = Self.page([root])
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/children/") {
                return .init(statusCode: 200, headers: [:], body: childPage, error: nil, releasedBy: gate)
            }
            return .init(statusCode: 200, headers: [:], body: roots, error: nil)
        }
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0009"))
        await viewModel.loadDestinations()
        let opening = Task { await viewModel.toggle(viewModel.destinations[0]) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }

        await viewModel.loadDestinations()
        gate.open()
        await opening.value

        XCTAssertEqual(viewModel.treeRows.map(\.document.id), [rootID])
        XCTAssertFalse(viewModel.treeRows[0].isExpanded)
    }

    func testAFailedLevelFoldsBackAndKeepsTheList() async throws {
        let root = Self.entry(id: rootID, title: "Root", depth: 1, numchild: 1, path: "0001")
        stubMoveSheet(list: [root], failChildren: true)
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0009"))
        await viewModel.loadDestinations()
        await viewModel.toggle(try XCTUnwrap(viewModel.destinations.first))

        XCTAssertEqual(viewModel.errorKey, .move_error_load)
        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID], "the failure does not blank the sheet")
        XCTAssertEqual(viewModel.treeRows.map(\.document.id), [rootID])
        XCTAssertFalse(try XCTUnwrap(viewModel.treeRows.first).isExpanded)

        let child = Self.entry(id: subpageID, title: "Child", depth: 2, path: "00010001")
        stubMoveSheet(list: [root], children: [rootID: [child]])
        await viewModel.retryFailedLoad()

        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.treeRows.map(\.document.id), [rootID, subpageID])
    }

    func testTheMovedPageAndItsDescendantsNeverAppear() async throws {
        let root = Self.entry(id: rootID, title: "Root", depth: 1, numchild: 3, path: "0001")
        let sibling = Self.entry(id: otherRootID, title: "Sibling", depth: 2, path: "00010002")
        let moving = Self.entry(id: documentID, title: "Moving", depth: 2, path: "00010001")
        let below = Self.entry(id: subpageID, title: "Below", depth: 3, path: "000100010001")
        stubMoveSheet(
            list: [root], children: [rootID: [sibling, moving, below]],
            searches: ["page": [root, sibling, moving, below]])
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "00010001"))
        await viewModel.loadDestinations()
        await viewModel.toggle(try XCTUnwrap(viewModel.destinations.first))

        XCTAssertEqual(viewModel.treeRows.map(\.document.id), [rootID, otherRootID])

        viewModel.query = "page"
        await viewModel.search()

        XCTAssertEqual(viewModel.searchResults.map(\.id), [rootID, otherRootID])
    }

    func testSearchFindsADeepPageAndMovingUnderItPostsThatPage() async throws {
        let deep = Self.entry(id: subpageID, title: "Deep page", depth: 3, path: "00020001")
        stubMoveSheet(
            list: [Self.entry(id: rootID, title: "Root", depth: 1, path: "0003")],
            searches: ["deep": [deep]])
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0001"))
        viewModel.query = "deep"
        await viewModel.search()

        await viewModel.move(under: try XCTUnwrap(viewModel.searchResults.first))

        XCTAssertTrue(viewModel.didMove)
        let body = MockURLProtocol.lastRequest.flatMap(bodyData(from:))
        let json = body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] }
        XCTAssertEqual(json?["position"], "last-child")
        XCTAssertEqual(json?["target_document_id"], subpageID.uuidString.lowercased())
    }

    func testTryAgainRepeatsTheSearchThatFailed() async {
        stubMoveSheet(list: [], failSearch: true)
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0001"))
        viewModel.query = "deep"
        await viewModel.search()
        XCTAssertEqual(viewModel.errorKey, .move_error_load)
        XCTAssertTrue(viewModel.searchResults.isEmpty)
        XCTAssertFalse(viewModel.isSearchEmpty, "the error already says why")

        let deep = Self.entry(id: subpageID, title: "Deep", depth: 2, path: "0002")
        stubMoveSheet(list: [], searches: ["deep": [deep]])
        await viewModel.retryFailedLoad()

        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.searchResults.map(\.id), [subpageID])
    }

    func testTryAgainRepeatsTheDestinationLoadThatFailed() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0001"))
        await viewModel.loadDestinations()
        XCTAssertEqual(viewModel.errorKey, .move_error_load)

        stubMoveSheet(list: [Self.entry(id: rootID, title: "Root", depth: 1, path: "0002")])
        await viewModel.retryFailedLoad()

        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID])
    }

    func testALateAnswerForAnOlderQueryIsDropped() async {
        let gate = MockURLProtocol.ResponseGate()
        let oldPage = Self.page([Self.entry(id: rootID, title: "Old", depth: 2, path: "0002")])
        let newPage = Self.page([Self.entry(id: otherRootID, title: "New", depth: 2, path: "0003")])
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("q=old") {
                return .init(statusCode: 200, headers: [:], body: oldPage, error: nil, releasedBy: gate)
            }
            return .init(statusCode: 200, headers: [:], body: newPage, error: nil)
        }
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0001"))
        viewModel.query = "old"
        let first = Task { await viewModel.search() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }

        viewModel.query = "new"
        await viewModel.search()
        gate.open()
        await first.value

        XCTAssertEqual(viewModel.searchResults.map(\.id), [otherRootID])
    }

    func testClearingTheSearchRestoresTheUnfoldedTree() async throws {
        let root = Self.entry(id: rootID, title: "Root", depth: 1, numchild: 1, path: "0001")
        let child = Self.entry(id: subpageID, title: "Child", depth: 2, path: "00010001")
        stubMoveSheet(list: [root], children: [rootID: [child]])
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0009"))
        await viewModel.loadDestinations()
        await viewModel.toggle(try XCTUnwrap(viewModel.destinations.first))
        let opened = viewModel.treeRows

        viewModel.query = "zzz"
        await viewModel.search()
        XCTAssertTrue(viewModel.isSearchEmpty)
        XCTAssertTrue(viewModel.treeRows == opened, "the tree stays put while the field is in use")

        viewModel.query = "  "
        await viewModel.search()

        XCTAssertFalse(viewModel.isFiltering)
        XCTAssertEqual(viewModel.treeRows, opened)
    }

    func testAPageThatCannotTakeAChildButHasChildrenCanBeOpenedButNotChosen() async throws {
        let blocked = Self.entry(
            id: rootID, title: "Blocked", depth: 1, abilities: #"{"children_create": false}"#, numchild: 1,
            path: "0001")
        let open = Self.entry(
            id: otherRootID, title: "Open", depth: 1, abilities: #"{"children_create": true}"#, path: "0002")
        let child = Self.entry(id: subpageID, title: "Child", depth: 2, path: "00010001")
        stubMoveSheet(
            list: [blocked, open], children: [rootID: [child]], searches: ["page": [blocked, open]])
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0009"))
        await viewModel.loadDestinations()

        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID, otherRootID])
        XCTAssertFalse(viewModel.canChoose(try XCTUnwrap(viewModel.destinations.first)))
        XCTAssertTrue(viewModel.canChoose(viewModel.destinations[1]))

        await viewModel.toggle(viewModel.destinations[0])

        XCTAssertEqual(viewModel.treeRows.map(\.document.id), [rootID, subpageID, otherRootID])
        XCTAssertFalse(viewModel.canChoose(viewModel.destinations[0]))
        XCTAssertTrue(viewModel.canChoose(try XCTUnwrap(viewModel.treeRows.dropFirst().first?.document)))

        viewModel.query = "page"
        await viewModel.search()

        XCTAssertEqual(viewModel.searchResults.map(\.id), [otherRootID], "search only offers a page that can be chosen")
    }

    func testASearchWaitsOutTheDebounceBeforeAsking() async {
        let gate = SleepGate()
        let log = RequestRecorder()
        stubMoveSheet(list: [], searches: ["q": []], log: log)
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "0001"),
            sleep: { try await gate.sleep($0) })
        viewModel.query = "q"
        let task = Task { await viewModel.search() }
        await waitUntil { gate.pendingCount == 1 }

        XCTAssertEqual(gate.durations, [.milliseconds(300)])
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/search/"), 0)

        gate.releaseNext()
        await task.value

        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/search/"), 1)
    }

    /// No row: the path and the depth come from one document read, and a descendant of that path
    /// is not a place this page can move to.
    func testAMissingRowLearnsItsPathFromTheDocumentAndDropsDescendants() async {
        let log = RequestRecorder()
        let moving = Self.entry(id: documentID, title: "Moving", depth: 2, path: "00010001")
        let below = Self.entry(id: subpageID, title: "Below", depth: 3, path: "000100010001")
        let root = Self.entry(id: rootID, title: "Root", depth: 1, path: "0002")
        stubMoveSheet(list: [root], searches: ["q": [below, root]], documentBody: moving, log: log)
        let viewModel = makeViewModel(makeEnvironment())
        await viewModel.loadDestinations()

        XCTAssertTrue(viewModel.offersHome)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: documentID.uuidString.lowercased()), 1)

        viewModel.query = "q"
        await viewModel.search()

        XCTAssertEqual(viewModel.searchResults.map(\.id), [rootID])
    }

    /// A row from a search made before an earlier move still says where the page used to be.
    func testARowFromBeforeAnEarlierMoveTakesThePagesPlaceFromTheServer() async {
        let moved = Self.entry(id: documentID, title: "Moving", depth: 2, path: "00010001")
        let below = Self.entry(id: subpageID, title: "Below", depth: 3, path: "000100010001")
        let root = Self.entry(id: rootID, title: "Root", depth: 1, path: "0001")
        stubMoveSheet(list: [root], searches: ["q": [below, root]], documentBody: moved)
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 1, path: "0009"))
        await viewModel.loadDestinations()
        XCTAssertTrue(viewModel.offersHome, "it is a subpage now")

        viewModel.query = "q"
        await viewModel.search()
        XCTAssertEqual(viewModel.searchResults.map(\.id), [rootID])
    }

    /// The end row asks once as it becomes ready, and a load in flight turns it away: it must not
    /// look ready while the moved page itself is still being read.
    func testTheNextPageIsNotOfferedUntilTheMovedPageHasBeenRead() async {
        let gate = MockURLProtocol.ResponseGate()
        let moving = Data(Self.entry(id: documentID, title: "Moving", depth: 2, path: "00010001").utf8)
        let root = Self.entry(id: rootID, title: "Root", depth: 1, path: "0001")
        let list = Data(
            """
            {"count": 40, "next": "https://docs.example.org/api/v1.0/documents/?page=2", "previous": null,
            "results": [\(root)]}
            """.utf8)
        let readsMoved = documentID.uuidString.lowercased()
        MockURLProtocol.stubHandler = { request in
            if request.url?.absoluteString.contains(readsMoved) == true {
                return .init(statusCode: 200, headers: [:], body: moving, error: nil, releasedBy: gate)
            }
            return .init(statusCode: 200, headers: [:], body: list, error: nil)
        }
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 2, path: "00010001"))
        let load = Task { await viewModel.loadDestinations() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID])
        XCTAssertNotEqual(viewModel.loadMoreState, .idle)
        gate.open()
        await load.value
        XCTAssertEqual(viewModel.loadMoreState, .idle)
    }

    func testClearingAFailedSearchKeepsTheErrorOfAFailedList() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let viewModel = makeViewModel(
            makeEnvironment(), row: document(id: documentID, title: "Moving", depth: 1, path: "0001"))
        await viewModel.loadDestinations()
        viewModel.query = "deep"
        await viewModel.search()
        viewModel.query = ""
        await viewModel.search()

        XCTAssertEqual(viewModel.errorKey, .move_error_load)
        XCTAssertFalse(viewModel.isEmpty)

        stubMoveSheet(list: [Self.entry(id: rootID, title: "Root", depth: 1, path: "0002")])
        await viewModel.retryFailedLoad()
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.destinations.map(\.id), [rootID])
    }

    func testOfflineSendsNothing() async {
        let log = RequestRecorder()
        let root = Self.entry(id: rootID, title: "Root", depth: 1, numchild: 1, path: "0001")
        let child = Self.entry(id: subpageID, title: "Child", depth: 2, path: "00010001")
        stubMoveSheet(list: [root], children: [rootID: [child]], searches: ["notes": [child]], log: log)
        let env = makeEnvironment()
        let viewModel = makeViewModel(
            env, row: document(id: documentID, title: "Moving", depth: 2, path: "0009"))
        await viewModel.loadDestinations()
        let gets = log.count(ofMethod: "GET")
        env.defaults.set(true, forKey: "schrift.workOffline")

        await viewModel.toggle(viewModel.destinations[0])
        viewModel.query = "notes"
        await viewModel.search()

        XCTAssertEqual(log.count(ofMethod: "GET"), gets, "opening a level and searching stay on device")
        XCTAssertEqual(viewModel.treeRows.map(\.document.id), [rootID])
        XCTAssertTrue(viewModel.searchResults.isEmpty)

        let localEnv = makeEnvironment()
        localEnv.defaults.set(true, forKey: "schrift.workOffline")
        let match = localEnv.coordinator.createLocalDocument(
            title: "Café notes", parentID: nil, ownerUserID: ownerID)
        _ = localEnv.coordinator.createLocalDocument(title: "Budget", parentID: nil, ownerUserID: ownerID)
        let moving = localEnv.coordinator.createLocalDocument(
            title: "Moving", parentID: nil, ownerUserID: ownerID)
        let localLog = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            localLog.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }
        let localModel = makeViewModel(localEnv, documentID: moving.id, row: moving)
        await localModel.loadDestinations()
        localModel.query = "CAFE"
        await localModel.search()

        XCTAssertEqual(localLog.count(ofMethod: "GET"), 0)
        XCTAssertEqual(localModel.visibleLocalDestinations.map(\.id), [match.id])
    }
}
