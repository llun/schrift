import XCTest

@testable import Schrift
@testable import SchriftCore

/// Duplicate: the copy the server makes, and the rule that it is never made from a body the
/// server has not seen yet.
@MainActor
final class OptionsDuplicateTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let copyID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let signedInUserID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!

    private var suiteNames: [String] = []
    private var directories: [URL] = []

    override func tearDown() async throws {
        for name in suiteNames { UserDefaults(suiteName: name)?.removePersistentDomain(forName: name) }
        suiteNames.removeAll()
        for directory in directories { try? FileManager.default.removeItem(at: directory) }
        directories.removeAll()
        MockURLProtocol.reset()
        try await super.tearDown()
    }

    private var copyResponse: Data {
        """
        {
            "id": "\(copyID.uuidString.lowercased())",
            "title": "Plan (copy)",
            "abilities": {},
            "link_reach": "restricted",
            "link_role": "reader",
            "created_at": "2026-01-15T10:30:00Z",
            "depth": 1,
            "numchild": 0,
            "path": "0002",
            "updated_at": "2026-01-15T10:30:00Z",
            "user_role": "owner"
        }
        """.data(using: .utf8)!
    }

    private struct Environment {
        let client: DocsAPIClient
        let coordinator: DocumentSaveCoordinator
        let drafts: PendingDraftStore
        let viewModel: OptionsViewModel
        let signedIn: SignedInUserStore
    }

    /// Every store on this test's own suite, so nothing lands in the shared domain and a later
    /// pass cannot issue a genuine request that escapes `MockURLProtocol`.
    private func makeEnvironment(pinRow: Document? = nil) -> Environment {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let suiteName = "OptionsDuplicateTests.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let replicaDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("OptionsDuplicateTests.\(UUID().uuidString)", isDirectory: true)
        directories.append(replicaDirectory)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: drafts,
            replicaStore: ReplicaStore(
                directory: replicaDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.remember(signedInUserID)
        let viewModel = OptionsViewModel(
            client: client, documentID: documentID, isFavorite: false, saveCoordinator: coordinator,
            signedInUser: signedIn, pinRow: pinRow)
        return Environment(
            client: client, coordinator: coordinator, drafts: drafts, viewModel: viewModel, signedIn: signedIn)
    }

    private func row(numchild: Int, duplicate: Bool = true) -> Document {
        var abilities = DocumentAbilities()
        abilities.update = true
        abilities.duplicate = duplicate
        abilities.destroy = true
        return Document(
            id: documentID, title: "Plan", abilities: abilities, linkReach: .restricted,
            linkRole: .reader, isFavorite: false, depth: 1, numchild: numchild, path: "0001",
            createdAt: .now, updatedAt: .now, userRole: .owner, creator: nil)
    }

    private func stubCopy(recorder: RequestRecorder = RequestRecorder(), gate: MockURLProtocol.ResponseGate? = nil)
        -> RequestRecorder
    {
        let body = copyResponse
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            return .init(statusCode: 201, headers: [:], body: body, error: nil, releasedBy: gate)
        }
        return recorder
    }

    /// From a list, beside the page's own editor: that editor hands over its edits first, the lists
    /// hear of the copy, and an earlier pin that failed does not stand in for the answer.
    func testARowsDuplicateFlushesTheOpenPageAndIsNotAnEarlierPinsFailure() async {
        let env = makeEnvironment(pinRow: row(numchild: 0))
        let me = Data("{\"id\":\"\(signedInUserID.uuidString)\"}".utf8)
        MockURLProtocol.stubHandler = { request in
            request.url?.path.contains("users/me") == true
                ? .init(statusCode: 200, headers: [:], body: me, error: nil)
                : .init(statusCode: 403, headers: ["Content-Type": "application/json"], body: Data(), error: nil)
        }
        XCTAssertTrue(
            env.coordinator.pins.queue(
                documentID: documentID, isPinned: true, row: row(numchild: 0), ownerUserID: signedInUserID))
        await env.coordinator.pins.sync(isBlocked: { _ in false })
        XCTAssertNotNil(env.viewModel.errorKey)
        _ = stubCopy()
        var flushes = 0
        var announcements = 0
        // The same page open in two places: the one that closes leaves the other's.
        let closed = NSObject()
        env.coordinator.registerOpenEditor(documentID, owner: closed) {}
        env.coordinator.registerOpenEditor(documentID, owner: self) { flushes += 1 }
        env.coordinator.unregisterOpenEditor(documentID, owner: closed)
        env.coordinator.observeListsOutdatedByLandedSave(self) { announcements += 1 }

        let actions = DocumentRowPageActions()
        actions.menu(
            for: row(numchild: 0), client: env.client, serverOrigin: "https://docs.example.org",
            saveCoordinator: env.coordinator, signedInUser: env.signedIn, availability: OnlineAvailability(),
            hasServerSubpages: false, loc: LocalizationStore()
        ).last?.handler()
        await waitUntil { actions.copy != nil }

        XCTAssertEqual(actions.copy?.id, copyID)
        XCTAssertNil(actions.toastMessage)
        XCTAssertEqual(flushes, 1)
        XCTAssertGreaterThan(announcements, 0)
    }

    /// The copy opens for reading, so the caller only needs the row the server answered with.
    func testACopyOfAPageWithoutSubpagesIsMadeOnTheTap() async {
        let env = makeEnvironment(pinRow: row(numchild: 0))
        let recorder = stubCopy()

        await env.viewModel.duplicate(withDescendants: false)

        XCTAssertEqual(env.viewModel.duplicatedDocument?.id, copyID)
        XCTAssertNil(env.viewModel.errorKey)
        XCTAssertFalse(env.viewModel.isDuplicating)
        XCTAssertEqual(recorder.count(ofMethod: "POST", urlContaining: "/duplicate/"), 1)
    }

    func testACopyOfAPageWithSubpagesAsksTheServerForThem() async throws {
        let env = makeEnvironment(pinRow: row(numchild: 2))
        XCTAssertTrue(env.viewModel.hasServerSubpages)
        _ = stubCopy()

        await env.viewModel.duplicate(withDescendants: true)

        let json = try XCTUnwrap(
            MockURLProtocol.lastRequest.flatMap(bodyData(from:))
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(json["with_descendants"] as? Bool, true)
    }

    /// A draft is a body the server does not have. Copying now would silently leave it out of the
    /// copy, so the copy is refused instead and the sheet says why.
    func testUnsentEditsBlockTheCopy() async {
        let env = makeEnvironment()
        env.drafts.save(
            PendingDraft(
                documentID: documentID, title: "Plan", markdown: "Unsent body", updatedAt: .now,
                ownerUserID: signedInUserID, serverOrigin: "https://docs.example.org"))
        let recorder = stubCopy()

        await env.viewModel.duplicate(withDescendants: false)

        XCTAssertEqual(env.viewModel.errorKey, .options_error_duplicate_unsaved)
        XCTAssertNil(env.viewModel.duplicatedDocument)
        XCTAssertEqual(recorder.count(ofMethod: "POST"), 0)
    }

    func testAFailedCopyReportsItAndOpensNothing() async {
        let env = makeEnvironment()
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }

        await env.viewModel.duplicate(withDescendants: false)

        XCTAssertEqual(env.viewModel.errorKey, .options_error_duplicate)
        XCTAssertNil(env.viewModel.duplicatedDocument)
        XCTAssertFalse(env.viewModel.isDuplicating)
    }

    /// The row says it is working, so the second tap has nothing to do.
    func testASecondTapWhileCopyingSendsNothing() async {
        let env = makeEnvironment()
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        _ = stubCopy(recorder: recorder, gate: gate)

        let first = Task { await env.viewModel.duplicate(withDescendants: false) }
        await waitUntil { env.viewModel.isDuplicating }
        await env.viewModel.duplicate(withDescendants: false)
        gate.open()
        await first.value

        XCTAssertEqual(recorder.count(ofMethod: "POST"), 1)
    }

    /// The row is disabled offline, and nothing is queued for a later replay either: a copy is a
    /// single request the server makes now, or not at all.
    func testOfflineCopiesNothing() async {
        let env = makeEnvironment()
        let recorder = stubCopy()

        await env.viewModel.duplicate(withDescendants: false, isOffline: true)

        XCTAssertEqual(recorder.count(ofMethod: "POST"), 0)
        XCTAssertNil(env.viewModel.duplicatedDocument)
        XCTAssertNil(env.viewModel.errorKey)
    }

    /// Answers a detail read with the page's place in the tree, and the copy to a POST.
    private func stubTree(_ paths: [UUID: String]) -> RequestRecorder {
        let recorder = RequestRecorder()
        let copy = copyResponse
        MockURLProtocol.stubHandler = { request in
            recorder.record(request)
            if request.httpMethod == "POST" { return .init(statusCode: 201, headers: [:], body: copy, error: nil) }
            guard let id = request.url.flatMap({ UUID(uuidString: $0.lastPathComponent) }), let path = paths[id] else {
                return .init(statusCode: 404, headers: [:], body: Data(), error: nil)
            }
            let body = String(decoding: copy, as: UTF8.self).replacingOccurrences(of: "\"0002\"", with: "\"\(path)\"")
            return .init(statusCode: 200, headers: [:], body: Data(body.utf8), error: nil)
        }
        return recorder
    }

    private func saveDraft(_ id: UUID, in env: Environment) {
        env.drafts.save(
            PendingDraft(
                documentID: id, title: "Other", markdown: "Unsent body", updatedAt: .now,
                ownerUserID: signedInUserID, serverOrigin: "https://docs.example.org"))
    }

    /// The server copies the sub-pages it holds, so a sub-page's unsent edits would be left out just
    /// as silently as the page's own, however deep it sits and whether or not this device listed it.
    /// A copy of the page alone does not touch them.
    func testASubpagesUnsentEditsBlockOnlyTheCopyThatTakesIt() async {
        let env = makeEnvironment(pinRow: row(numchild: 1))
        let grandchild = UUID()
        saveDraft(grandchild, in: env)
        let recorder = stubTree([documentID: "0001", grandchild: "000100030007"])

        await env.viewModel.duplicate(withDescendants: true)

        XCTAssertEqual(env.viewModel.errorKey, .options_error_duplicate_unsaved)
        XCTAssertEqual(recorder.count(ofMethod: "POST"), 0)

        await env.viewModel.duplicate(withDescendants: false)

        XCTAssertEqual(env.viewModel.duplicatedDocument?.id, copyID)
    }

    /// Edits waiting on a page outside the subtree, or on one that is gone, are not in the copy.
    func testUnsentEditsElsewhereDoNotBlockACopyWithSubpages() async {
        let env = makeEnvironment(pinRow: row(numchild: 1))
        let elsewhere = UUID()
        saveDraft(elsewhere, in: env)
        saveDraft(UUID(), in: env)
        _ = stubTree([documentID: "0001", elsewhere: "00020001"])

        await env.viewModel.duplicate(withDescendants: true)

        XCTAssertNil(env.viewModel.errorKey)
        XCTAssertEqual(env.viewModel.duplicatedDocument?.id, copyID)
    }

    /// A page made here under this one exists nowhere else, so the copy cannot have it: the app asks
    /// which pages to take, and refuses the answer it cannot give in full.
    func testASubpageOnlyOnThisDeviceIsAskedAboutAndBlocksTheFullCopy() async {
        let env = makeEnvironment(pinRow: row(numchild: 0))
        XCTAssertFalse(env.viewModel.asksAboutSubpages)
        env.coordinator.savePendingCreateForTesting(
            PendingDocumentCreate(
                localID: UUID(), title: "New", parentID: documentID, createdAt: .now,
                serverOrigin: "https://docs.example.org", ownerUserID: signedInUserID))
        let recorder = stubTree([documentID: "0001"])

        XCTAssertTrue(env.viewModel.asksAboutSubpages)
        await env.viewModel.duplicate(withDescendants: true)

        XCTAssertEqual(env.viewModel.errorKey, .options_error_duplicate_unsaved)
        XCTAssertEqual(recorder.count(ofMethod: "POST", urlContaining: "/duplicate/"), 0)
    }

    /// A page created here whose record the server has, but not yet its text: the copy would take
    /// the empty page. Its text is filed under the local id, so the server's id has to stand in.
    func testAPageTheServerHasWithoutItsTextBlocksTheFullCopy() async {
        let env = makeEnvironment(pinRow: row(numchild: 1))
        let serverID = UUID()
        env.coordinator.savePendingCreateForTesting(
            PendingDocumentCreate(
                localID: UUID(), title: "New", parentID: documentID, createdAt: .now,
                serverOrigin: "https://docs.example.org", ownerUserID: signedInUserID, syncedServerID: serverID))

        XCTAssertEqual(env.coordinator.serverPagesWithUnsentEdits(), [serverID])

        XCTAssertTrue(env.coordinator.holdsUnsentEdits(documentID: serverID), "nor can it be copied alone")

        _ = stubTree([documentID: "0001", serverID: "00010002"])
        await env.viewModel.duplicate(withDescendants: true)
        XCTAssertEqual(env.viewModel.errorKey, .options_error_duplicate_unsaved)
    }
}
