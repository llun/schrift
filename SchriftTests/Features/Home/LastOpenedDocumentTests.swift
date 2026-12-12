import XCTest

@testable import Schrift
@testable import SchriftCore

/// The split view's "reopen the last document" store, decision, and server fetch. The view
/// wiring itself is covered here; the compact shell never builds `HomeSplitView`.
@MainActor
final class LastOpenedDocumentTests: XCTestCase {
    private var userDefaults: InMemoryUserDefaults!
    private var hasSelection = false
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let origin = "https://docs.example.org"
    private let accountA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let accountB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let documentID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private let otherDocumentID = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!

    override func setUp() {
        super.setUp()
        userDefaults = InMemoryUserDefaults()
        hasSelection = false
        SignedInUserStore(userDefaults: userDefaults).remember(accountA)
        // The restore runs once per process; each test starts a fresh launch.
        LastOpenedDocumentRestorer.resetAfterSignOut()
    }

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeStore() -> LastOpenedDocumentStore {
        LastOpenedDocumentStore(userDefaults: userDefaults)
    }

    private func makeClient() -> DocsAPIClient {
        DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
    }

    // `nonisolated`: read from inside `@Sendable` MockURLProtocol stub handlers.
    private nonisolated static func documentFixture(
        id: UUID, title: String = "Roadmap", isFavorite: Bool = true, linkReach: String = "public",
        linkRole: String = "editor", userRole: String = "editor", canUpdate: Bool = true
    ) -> Data {
        """
        {
            "id": "\(id.uuidString.lowercased())",
            "title": "\(title)",
            "excerpt": null,
            "abilities": {"update": \(canUpdate ? "true" : "false")},
            "computed_link_reach": "\(linkReach)",
            "computed_link_role": "\(linkRole)",
            "created_at": "2026-01-15T10:30:00Z",
            "creator": null,
            "depth": 2,
            "link_role": "\(linkRole)",
            "link_reach": "\(linkReach)",
            "numchild": 0,
            "path": "00010002",
            "updated_at": "2026-01-15T10:30:00Z",
            "user_role": "\(userRole)",
            "is_favorite": \(isFavorite ? "true" : "false")
        }
        """.data(using: .utf8)!
    }

    private func decodeDocument(id: UUID, title: String = "Known row") throws -> Document {
        try JSONDecoder.docsAPI.decode(Document.self, from: Self.documentFixture(id: id, title: title))
    }

    // MARK: - Store

    func testStoreRoundTripsTheDocument() {
        makeStore().remember(documentID, serverOrigin: origin)

        XCTAssertEqual(makeStore().documentID(serverOrigin: origin), documentID)
    }

    func testStoreScopesByAccount() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let signedInUser = SignedInUserStore(userDefaults: userDefaults)

        signedInUser.remember(accountB)
        XCTAssertNil(store.documentID(serverOrigin: origin))
        signedInUser.remember(accountA)
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testStoreScopesByServer() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)

        XCTAssertNil(store.documentID(serverOrigin: "https://other.example.org"))
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testNoAccountReadsAndWritesNothing() {
        SignedInUserStore(userDefaults: userDefaults).clear()
        let store = makeStore()

        store.remember(documentID, serverOrigin: origin)

        XCTAssertNil(store.documentID(serverOrigin: origin))
        XCTAssertNil(userDefaults.data(forKey: "dev.llun.Schrift.lastOpenedDocuments"))
    }

    func testForgetDropsOnlyThatAccountAndServer() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        store.remember(otherDocumentID, serverOrigin: "https://other.example.org")

        store.forget(serverOrigin: origin)

        XCTAssertNil(store.documentID(serverOrigin: origin))
        XCTAssertEqual(store.documentID(serverOrigin: "https://other.example.org"), otherDocumentID)
    }

    func testForgetMatchingDocumentIDLeavesANewerSelectionAlone() {
        let store = makeStore()
        store.remember(otherDocumentID, serverOrigin: origin)

        store.forget(documentID: documentID, serverOrigin: origin)
        XCTAssertEqual(store.documentID(serverOrigin: origin), otherDocumentID)

        store.forget(documentID: otherDocumentID, serverOrigin: origin)
        XCTAssertNil(store.documentID(serverOrigin: origin))
    }

    func testRemoveAllClearsEverything() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)

        store.removeAll()

        XCTAssertNil(store.documentID(serverOrigin: origin))
    }

    func testAnUnreadableBlobReadsAsEmptyAndIsReplacedBySaving() {
        userDefaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.lastOpenedDocuments")
        let store = makeStore()
        XCTAssertNil(store.documentID(serverOrigin: origin))

        store.remember(documentID, serverOrigin: origin)

        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    // MARK: - Restore decision

    func testNothingRememberedDoesNothing() {
        XCTAssertEqual(
            lastOpenedDocumentRestore(remembered: nil, isPendingDelete: { _ in false }), .none)
    }

    func testPendingDeleteIsForgotten() {
        XCTAssertEqual(
            lastOpenedDocumentRestore(remembered: documentID, isPendingDelete: { _ in true }),
            .forget)
    }

    func testRememberedDocumentOpensWhenNotPendingDelete() {
        XCTAssertEqual(
            lastOpenedDocumentRestore(remembered: documentID, isPendingDelete: { _ in false }),
            .open(documentID))
    }

    // MARK: - Restorer

    func testKnownDocumentReusesLoadedRowWithoutARequest() async throws {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let known = try decodeDocument(id: documentID, title: "Pinned notes")
        let recorder = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        let restored = await LastOpenedDocumentRestorer(store: store).restore(
            serverOrigin: origin,
            client: makeClient(),
            hasSelection: { false },
            isPendingDelete: { _ in false },
            knownDocument: { $0 == self.documentID ? known : nil }
        )

        XCTAssertEqual(restored, known)
        XCTAssertEqual(recorder.methods, [], "a row already in the lists opens without waiting for the server")
    }

    func testUnlistedDocumentFetchesAndOpensTheRealRow() async throws {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let body = Self.documentFixture(
            id: documentID, title: "Subpage spec", isFavorite: true,
            linkReach: "public", linkRole: "editor", userRole: "editor", canUpdate: true)
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: body, error: nil)
        }

        let restored = await LastOpenedDocumentRestorer(store: store).restore(
            serverOrigin: origin,
            client: makeClient(),
            hasSelection: { false },
            isPendingDelete: { _ in false },
            knownDocument: { _ in nil }
        )

        let document = try XCTUnwrap(restored)
        XCTAssertEqual(document.id, documentID)
        XCTAssertEqual(document.title, "Subpage spec")
        XCTAssertTrue(document.isFavorite)
        XCTAssertEqual(document.linkReach, .public)
        XCTAssertEqual(document.linkRole, .editor)
        XCTAssertEqual(document.userRole, .editor)
        XCTAssertTrue(document.abilities.update)
        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            "https://docs.example.org/api/v1.0/documents/\(documentID.uuidString.lowercased())/")
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testUnlistedDocumentRefusedWith404Or403IsForgotten() async {
        for statusCode in [404, 403] {
            LastOpenedDocumentRestorer.resetAfterSignOut()
            MockURLProtocol.reset()
            let store = makeStore()
            store.remember(documentID, serverOrigin: origin)
            MockURLProtocol.stubHandler = { _ in
                .init(
                    statusCode: statusCode,
                    headers: ["Content-Type": "application/json"],
                    body: Data(#"{"detail":"Refused"}"#.utf8),
                    error: nil)
            }

            let restored = await LastOpenedDocumentRestorer(store: store).restore(
                serverOrigin: origin,
                client: makeClient(),
                hasSelection: { false },
                isPendingDelete: { _ in false },
                knownDocument: { _ in nil }
            )

            XCTAssertNil(restored, "HTTP \(statusCode) must keep the blank page")
            XCTAssertNil(
                store.documentID(serverOrigin: origin),
                "JSON HTTP \(statusCode) must forget the remembered document")
            XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
            XCTAssertEqual(
                MockURLProtocol.lastRequest?.url?.absoluteString,
                "https://docs.example.org/api/v1.0/documents/\(documentID.uuidString.lowercased())/")
        }
    }

    /// The server answers a trashed page's owner with a 200 that refuses `update`, not a 404.
    func testAPageInTheTrashIsForgottenInsteadOfReopenedReadOnly() async {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let body = Self.documentFixture(id: documentID, userRole: "owner", canUpdate: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let restored = await LastOpenedDocumentRestorer(store: store).restore(
            serverOrigin: origin,
            client: makeClient(),
            hasSelection: { false },
            isPendingDelete: { _ in false },
            knownDocument: { _ in nil }
        )

        XCTAssertNil(restored)
        XCTAssertNil(store.documentID(serverOrigin: origin))
    }

    func testAPageTheAccountCanOnlyReadStillReopens() async {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let body = Self.documentFixture(id: documentID, userRole: "reader", canUpdate: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let restored = await LastOpenedDocumentRestorer(store: store).restore(
            serverOrigin: origin,
            client: makeClient(),
            hasSelection: { false },
            isPendingDelete: { _ in false },
            knownDocument: { _ in nil }
        )

        XCTAssertEqual(restored?.id, documentID)
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    /// A page the account can only read is not in the trash, and neither is one nobody answered for.
    func testOnlyAnOwnersRefusedPageIsInTheTrash() async {
        let cases: [(role: String, canUpdate: Bool, status: Int, inTrash: Bool)] = [
            ("owner", false, 200, true), ("owner", true, 200, false), ("reader", false, 200, false),
            ("owner", false, 500, false),
        ]
        for (role, canUpdate, status, inTrash) in cases {
            let body = Self.documentFixture(id: documentID, userRole: role, canUpdate: canUpdate)
            MockURLProtocol.stubHandler = { _ in .init(statusCode: status, headers: [:], body: body, error: nil) }
            let answer = await LastOpenedDocumentRestorer(store: makeStore()).isInTrash(
                documentID, client: makeClient())
            XCTAssertEqual(answer, inTrash, "\(role), update \(canUpdate), HTTP \(status)")
        }
        let trashed = Self.documentFixture(id: documentID, userRole: "owner", canUpdate: false)
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: trashed, error: nil) }
        let afterSignOut = await LastOpenedDocumentRestorer(store: makeStore()).isInTrash(
            documentID, client: makeClient(), signIn: { false })
        XCTAssertFalse(afterSignOut, "an answer for an earlier sign-in decides nothing")
    }

    func testTransientFetchFailuresKeepBlankPageAndDoNotForget() async {
        let cases: [(label: String, stub: MockURLProtocol.Stub)] = [
            ("offline", .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))),
            ("timeout", .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.timedOut))),
            ("500", .init(statusCode: 500, headers: [:], body: Data(), error: nil)),
            ("401", .init(statusCode: 401, headers: [:], body: Data(), error: nil)),
            (
                "html 404",
                .init(
                    statusCode: 404, headers: ["Content-Type": "text/html; charset=utf-8"],
                    body: Data("<h1>Not Found</h1>".utf8), error: nil)
            ),
            (
                "proxy html 403",
                .init(
                    statusCode: 403, headers: ["Content-Type": "text/html"],
                    body: Data("<h1>Forbidden</h1>".utf8), error: nil)
            ),
        ]

        for entry in cases {
            LastOpenedDocumentRestorer.resetAfterSignOut()
            MockURLProtocol.reset()
            let store = makeStore()
            store.remember(documentID, serverOrigin: origin)
            let stub = entry.stub
            MockURLProtocol.stubHandler = { _ in stub }

            let restored = await LastOpenedDocumentRestorer(store: store).restore(
                serverOrigin: origin,
                client: makeClient(),
                hasSelection: { false },
                isPendingDelete: { _ in false },
                knownDocument: { _ in nil }
            )

            XCTAssertNil(restored, "\(entry.label) must keep the blank page")
            XCTAssertEqual(
                store.documentID(serverOrigin: origin), documentID,
                "\(entry.label) must leave the remembered document for the next launch")
        }
    }

    func testOfflineUnlistedDocumentMakesNoRequestAndDoesNotForget() async {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let recorder = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        let restored = await LastOpenedDocumentRestorer(store: store).restore(
            serverOrigin: origin,
            client: makeClient(),
            isOffline: { true },
            hasSelection: { false },
            isPendingDelete: { _ in false },
            knownDocument: { _ in nil }
        )

        XCTAssertNil(restored)
        XCTAssertEqual(recorder.methods, [])
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testDeepLinkSelectionWins() async {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)
        let recorder = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        let first = await restorer.restore(
            serverOrigin: origin, client: makeClient(),
            hasSelection: { true }, isPendingDelete: { _ in false }, knownDocument: { _ in nil })
        // The launch selection is final: a later attempt does not override it.
        let second = await restorer.restore(
            serverOrigin: origin, client: makeClient(),
            hasSelection: { false }, isPendingDelete: { _ in false }, knownDocument: { _ in nil })

        XCTAssertNil(first)
        XCTAssertNil(second)
        XCTAssertEqual(recorder.methods, [])
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testUserSelectionWhileFetchIsInFlightDropsTheResult() async {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)
        let gate = MockURLProtocol.ResponseGate()
        let body = Self.documentFixture(id: documentID, title: "Remembered")
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: body, error: nil, releasedBy: gate)
        }

        let client = makeClient()
        let task = Task { @MainActor in
            await restorer.restore(
                serverOrigin: origin,
                client: client,
                hasSelection: { self.hasSelection },
                isPendingDelete: { _ in false },
                knownDocument: { _ in nil }
            )
        }

        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        hasSelection = true
        restorer.remember(otherDocumentID, serverOrigin: origin)
        gate.open()

        let restored = await task.value
        XCTAssertNil(restored)
        XCTAssertEqual(store.documentID(serverOrigin: origin), otherDocumentID)
    }

    func testStaleRefusalWhileUserSelectedAnotherDocumentDoesNotForgetTheNewSelection() async {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)
        let gate = MockURLProtocol.ResponseGate()
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 404,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"detail":"Not found."}"#.utf8),
                error: nil,
                releasedBy: gate)
        }

        let client = makeClient()
        let task = Task { @MainActor in
            await restorer.restore(
                serverOrigin: origin,
                client: client,
                hasSelection: { self.hasSelection },
                isPendingDelete: { _ in false },
                knownDocument: { _ in nil }
            )
        }

        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        hasSelection = true
        restorer.remember(otherDocumentID, serverOrigin: origin)
        gate.open()

        let restored = await task.value
        XCTAssertNil(restored)
        XCTAssertEqual(store.documentID(serverOrigin: origin), otherDocumentID)
    }

    func testSignInChangeDuringFetchDropsResultAndDoesNotForget() async {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)
        let gate = MockURLProtocol.ResponseGate()
        let handover = Counter()
        MockURLProtocol.stubHandler = { _ in
            .init(
                statusCode: 403,
                headers: ["Content-Type": "application/json"],
                body: Data(#"{"detail":"Forbidden"}"#.utf8),
                error: nil,
                releasedBy: gate)
        }

        let client = makeClient()
        let task = Task { @MainActor in
            await restorer.restore(
                serverOrigin: origin,
                client: client,
                hasSelection: { false },
                isPendingDelete: { _ in false },
                knownDocument: { _ in nil },
                signIn: { handover.current == 0 }
            )
        }

        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        _ = handover.next()
        gate.open()

        let restored = await task.value
        XCTAssertNil(restored)
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testRestoresOnce() async throws {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)
        let known = try decodeDocument(id: documentID)

        let first = await restorer.restore(
            serverOrigin: origin, client: makeClient(),
            hasSelection: { false }, isPendingDelete: { _ in false }, knownDocument: { _ in known })
        let second = await restorer.restore(
            serverOrigin: origin, client: makeClient(),
            hasSelection: { false }, isPendingDelete: { _ in false }, knownDocument: { _ in known })

        XCTAssertEqual(first, known)
        XCTAssertNil(second)
    }

    func testARebuiltSplitViewDoesNotRestoreAgain() async throws {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let known = try decodeDocument(id: documentID)

        let first = await LastOpenedDocumentRestorer(store: store).restore(
            serverOrigin: origin, client: makeClient(),
            hasSelection: { false }, isPendingDelete: { _ in false }, knownDocument: { _ in known })
        // The size class flipped compact↔regular: a new restorer, same process.
        let second = await LastOpenedDocumentRestorer(store: store).restore(
            serverOrigin: origin, client: makeClient(),
            hasSelection: { false }, isPendingDelete: { _ in false }, knownDocument: { _ in known })

        XCTAssertEqual(first, known)
        XCTAssertNil(second)
    }

    func testPendingDeleteIsForgottenAndNotOpened() async {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let recorder = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 500, headers: [:], body: Data(), error: nil)
        }

        let restored = await LastOpenedDocumentRestorer(store: store).restore(
            serverOrigin: origin,
            client: makeClient(),
            hasSelection: { false },
            isPendingDelete: { _ in true },
            knownDocument: { _ in nil }
        )

        XCTAssertNil(restored)
        XCTAssertEqual(recorder.methods, [])
        XCTAssertNil(store.documentID(serverOrigin: origin))
    }

    func testRememberAndForget() {
        let restorer = LastOpenedDocumentRestorer(store: makeStore())

        restorer.remember(documentID, serverOrigin: origin)
        XCTAssertEqual(makeStore().documentID(serverOrigin: origin), documentID)

        restorer.forget(serverOrigin: origin)
        XCTAssertNil(makeStore().documentID(serverOrigin: origin))
    }
}
