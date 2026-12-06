import XCTest

@testable import Schrift
@testable import SchriftCore

/// Deletions queued while the server could not be reached: the tombstone mirror, and the
/// suppressions that keep every other pipeline off a document the user has asked to delete.
@MainActor
final class DocumentSaveCoordinatorDeleteTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let origin = "https://docs.example.org"
    private let user = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let otherUser = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
    private let serverID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let otherServerID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    private var cacheDirectory: URL!
    private var suiteNames: [String] = []

    override func setUp() async throws {
        try await super.setUp()
        cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DeleteTests-\(UUID().uuidString)", isDirectory: true)
        suiteNames = []
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        try? FileManager.default.removeItem(at: cacheDirectory)
        for name in suiteNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        try await super.tearDown()
    }

    private struct Environment {
        let coordinator: DocumentSaveCoordinator
        let drafts: PendingDraftStore
        let creates: PendingDocumentCreateStore
        let deletes: PendingDocumentDeleteStore
        let attachments: PendingAttachmentStore
        let lists: DocumentCacheStore
        let children: DocumentChildrenCacheStore
        let defaults: UserDefaults
    }

    /// Every store on this test's own suite — the create *and* delete stores especially. A
    /// coordinator that falls back to `UserDefaults.standard` writes real records into the
    /// shared domain, and a later pass then issues a genuine `/users/me/` that escapes
    /// `MockURLProtocol` and stalls the run for a minute.
    private func makeEnvironment(
        sharing defaults: UserDefaults? = nil, serverOrigin: String? = nil,
        replicaInterrupt: (@Sendable (ReplicaStore.Operation, ReplicaStore.Boundary) throws -> Void)? = nil
    ) -> Environment {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let defaults =
            defaults
            ?? {
                let name = "DeleteTests.\(UUID().uuidString)"
                suiteNames.append(name)
                let fresh = UserDefaults(suiteName: name)!
                SignedInUserStore(userDefaults: fresh).remember(user)
                return fresh
            }()
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        let deletes = PendingDocumentDeleteStore(userDefaults: defaults)
        let attachments = PendingAttachmentStore(
            userDefaults: defaults, directory: cacheDirectory.appendingPathComponent("Attachments"))
        let lists = DocumentCacheStore(userDefaults: defaults)
        let children = DocumentChildrenCacheStore(userDefaults: defaults)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: drafts,
            replicaStore: ReplicaStore(
                directory: cacheDirectory.appendingPathComponent("ReplicaDrafts"),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults), interrupt: replicaInterrupt),
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates, deleteStore: deletes, attachmentStore: attachments,
            listCache: lists, childrenCache: children,
            serverOrigin: serverOrigin ?? origin, appBuild: "1", backgroundTasks: .noop, sleep: neverSleep)
        return Environment(
            coordinator: coordinator,
            drafts: drafts, creates: creates, deletes: deletes, attachments: attachments,
            lists: lists, children: children, defaults: defaults)
    }

    /// The state the suppressions exist for: a deletion that is queued and **still unsent**,
    /// against a server that answers 404 for the document itself.
    ///
    /// The DELETE fails transiently so the tombstone survives the pass — otherwise the
    /// deletion completes and takes the draft with it *legitimately*, and the test proves
    /// nothing about the suppressions. The 404 on everything else is what a queued deletion
    /// actually predicts (our own DELETE may have landed in a pass that died before its
    /// cleanup) and is indistinguishable from a co-author's delete — which is exactly why
    /// the sync pass must not act on it.
    private func stubGoneServer(log: RequestRecorder) {
        let userBody = Data(
            """
            {"id": "\(user.uuidString.lowercased())", "email": "a@example.org"}
            """.utf8)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "GET", url.hasSuffix("users/me/") {
                return .init(statusCode: 200, headers: [:], body: userBody, error: nil)
            }
            if request.httpMethod == "DELETE" {
                return .init(
                    statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
            }
            return .init(
                statusCode: 404, headers: ["Content-Type": "application/json"],
                body: Data(#"{"detail":"Not found."}"#.utf8), error: nil)
        }
    }

    /// `/users/me/` plus a server that accepts the DELETE. `deleteStatus` drives the outcome
    /// ladder; everything else answers 200 so nothing unrelated fails for the wrong reason.
    private func stubDeletePipeline(
        log: RequestRecorder, deleteStatus: Int = 204, deleteError: Error? = nil,
        releasedBy gate: MockURLProtocol.ResponseGate? = nil
    ) {
        let userBody = Data(
            """
            {"id": "\(user.uuidString.lowercased())", "email": "a@example.org"}
            """.utf8)
        let documentBody = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Doc", "content": "",
             "abilities": {}, "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-01T12:00:00Z",
             "depth": 1, "numchild": 0, "path": "00000A", "link_reach": "restricted",
             "link_role": "reader", "user_role": "owner"}
            """.utf8)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "GET", url.hasSuffix("users/me/") {
                return .init(statusCode: 200, headers: [:], body: userBody, error: nil)
            }
            if request.httpMethod == "DELETE" {
                return .init(
                    statusCode: deleteStatus, headers: ["Content-Type": "application/json"],
                    body: Data(#"{"detail":"."}"#.utf8), error: deleteError, releasedBy: gate)
            }
            return .init(statusCode: 200, headers: [:], body: documentBody, error: nil)
        }
    }

    /// Like `stubDeletePipeline`, but the server **stops serving the document** once it has
    /// accepted the DELETE — which is what a real one does. The original stub kept answering
    /// 200 for `formatted-content` afterwards, so any test using it exercised a server that had
    /// simultaneously deleted the document and still served it, and could not see what the rest
    /// of the pass does with a 404 the pass itself caused.
    private func stubDeleteThenGone(log: RequestRecorder, releasedBy gate: MockURLProtocol.ResponseGate? = nil) {
        let userBody = Data(
            """
            {"id": "\(user.uuidString.lowercased())", "email": "a@example.org"}
            """.utf8)
        let documentBody = Data(
            """
            {"id": "\(serverID.uuidString.lowercased())", "title": "Doc", "content": "server body",
             "abilities": {}, "created_at": "2026-03-01T12:00:00Z", "updated_at": "2026-03-01T12:00:00Z",
             "depth": 1, "numchild": 0, "path": "00000A", "link_reach": "restricted",
             "link_role": "reader", "user_role": "owner"}
            """.utf8)
        let deleted = DeletedFlag()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "GET", url.hasSuffix("users/me/") {
                return .init(statusCode: 200, headers: [:], body: userBody, error: nil)
            }
            if request.httpMethod == "DELETE" {
                deleted.set()
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil, releasedBy: gate)
            }
            if deleted.isSet {
                return .init(
                    statusCode: 404, headers: ["Content-Type": "application/json"],
                    body: Data(#"{"detail":"Not found."}"#.utf8), error: nil)
            }
            return .init(statusCode: 200, headers: [:], body: documentBody, error: nil)
        }
    }

    /// Thread-safe because the stub handler runs on URLSession's protocol thread.
    private final class DeletedFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }

    /// The fan-out keys observers on object identity, so a test needs something to be.
    @MainActor private final class Announcements {
        var ids: [UUID] = []
    }

    private func documentFixture(_ id: UUID, title: String = "Doc") -> Document {
        Document(
            id: id, title: title, excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: false,
            depth: 1, numchild: 0, path: "0001",
            createdAt: Date(), updatedAt: Date(), userRole: nil, creator: nil)
    }

    private func draft(_ documentID: UUID, markdown: String = "the user's only copy") -> PendingDraft {
        PendingDraft(
            documentID: documentID, title: "Doc", markdown: markdown, updatedAt: Date(),
            baseline: DraftBaseline(serverUpdatedAt: Date(timeIntervalSince1970: 1), markdown: "", title: "Doc"))
    }

    // MARK: - The mirror

    func testQueueingADeletionMirrorsItAndBumpsTheVersion() {
        let env = makeEnvironment()
        let before = env.coordinator.pendingDeletesVersion

        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)

        XCTAssertTrue(env.coordinator.isPendingDelete(documentID: serverID))
        XCTAssertGreaterThan(env.coordinator.pendingDeletesVersion, before, "so rows re-render")
        XCTAssertEqual(
            env.deletes.pendingDelete(for: serverID, serverOrigin: origin, ownerUserID: user)?.ownerUserID,
            user, "and it is on disk")
    }

    func testUndoingADeletionRemovesTheTombstoneEverywhere() {
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let queued = env.coordinator.pendingDeletesVersion

        env.coordinator.cancelPendingDelete(documentID: serverID)

        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID))
        XCTAssertNil(env.deletes.pendingDelete(for: serverID, serverOrigin: origin, ownerUserID: user))
        XCTAssertGreaterThan(env.coordinator.pendingDeletesVersion, queued, "so rows un-strike")
    }

    func testUndoingSomethingNeverQueuedChangesNothing() {
        let env = makeEnvironment()
        let before = env.coordinator.pendingDeletesVersion

        env.coordinator.cancelPendingDelete(documentID: serverID)

        XCTAssertEqual(env.coordinator.pendingDeletesVersion, before, "no spurious re-render")
    }

    /// A tombstone is rehydrated before anything can run, so the suppressions are in force
    /// from this process's very first sync pass — which `recoverDrafts()` starts as soon as
    /// Home loads.
    func testATombstoneSurvivesARelaunch() {
        let first = makeEnvironment()
        first.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)

        let relaunched = makeEnvironment(sharing: first.defaults)

        XCTAssertTrue(relaunched.coordinator.isPendingDelete(documentID: serverID))
    }

    /// **Device-wide protection is unconditional, while session gates are scoped.** A tombstone
    /// queued against another server — or by another account — is still mirrored so device-wide
    /// protections (`hasPendingDeleteOnAnyServer`) keep replicas and caches safe, while
    /// `isPendingDelete` and `isListablePendingDelete` stay false so it never blocks or locks
    /// this session.
    func testAForeignTombstoneIsStillProtective() {
        let elsewhere = makeEnvironment(serverOrigin: "https://other.example.org")
        elsewhere.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: otherUser)

        let here = makeEnvironment(sharing: elsewhere.defaults)

        XCTAssertTrue(here.coordinator.hasPendingDeleteOnAnyServer(documentID: serverID), "device-wide protection")
        XCTAssertFalse(
            here.coordinator.isPendingDelete(documentID: serverID),
            "never blocks this server's session")
        XCTAssertFalse(
            here.coordinator.isListablePendingDelete(documentID: serverID, currentUserID: user),
            "and never shown to this session")
    }

    /// The same document id on two servers is two documents. A deletion on server B must not
    /// purge server A's checkpointed create — its record, its draft, or its sub-pages.
    func testADeletionOnAnotherServerNeverTouchesThisServersCheckpointedRecord() throws {
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(title: "Local", parentID: nil, ownerUserID: user)
        var record = try XCTUnwrap(env.creates.create(for: local.id))
        record.syncedServerID = serverID
        env.creates.save(record)

        let elsewhere = makeEnvironment(sharing: env.defaults, serverOrigin: "https://other.example.org")
        elsewhere.coordinator.completeImmediateDelete(documentID: serverID)

        XCTAssertNotNil(env.creates.create(for: local.id), "server A's create survives a delete on server B")
        XCTAssertNotNil(env.drafts.draft(for: local.id), "and so does its draft")
    }

    /// B's editor must not see A's tombstone, and its undo must not cancel A's queued deletion.
    func testAnotherServersTombstoneIsNeverShownOrUndoneHere() {
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)

        let elsewhere = makeEnvironment(sharing: env.defaults, serverOrigin: "https://other.example.org")
        XCTAssertFalse(
            elsewhere.coordinator.isListablePendingDelete(documentID: serverID, currentUserID: user),
            "server B's editor is not offered an undo of server A's deletion")

        elsewhere.coordinator.cancelPendingDelete(documentID: serverID)

        XCTAssertNotNil(
            env.deletes.pendingDelete(for: serverID, serverOrigin: origin, ownerUserID: user),
            "server A's queued deletion is untouched by an undo on server B")
    }

    /// Each server keeps its own tombstone for the same document id, and an undo removes only
    /// the one it was made against.
    func testEachServerKeepsItsOwnTombstoneForTheSameDocument() {
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let elsewhere = makeEnvironment(sharing: env.defaults, serverOrigin: "https://other.example.org")
        elsewhere.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)

        XCTAssertEqual(env.deletes.allDeletes().count, 2)

        elsewhere.coordinator.cancelPendingDelete(documentID: serverID)

        XCTAssertNotNil(env.deletes.pendingDelete(for: serverID, serverOrigin: origin, ownerUserID: user))
        XCTAssertNil(
            env.deletes.pendingDelete(
                for: serverID, serverOrigin: "https://other.example.org", ownerUserID: user))
    }

    // MARK: - What may be shown

    func testAQueuedDeletionIsShownToTheAccountThatQueuedIt() {
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)

        XCTAssertTrue(env.coordinator.isListablePendingDelete(documentID: serverID, currentUserID: user))
    }

    /// Tombstones survive sign-out and the metadata caches are neither account-scoped nor
    /// cleared, so an unscoped predicate would strike user A's document through user B's
    /// lists — and offer B a button that cancels A's deletion.
    func testAQueuedDeletionIsNeverShownToAnotherAccount() {
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)

        XCTAssertFalse(env.coordinator.isListablePendingDelete(documentID: serverID, currentUserID: otherUser))
        XCTAssertFalse(
            env.coordinator.isListablePendingDelete(documentID: serverID, currentUserID: nil),
            "and not before /users/me/ has ever answered either")
    }

    /// "I don't know whose this is" must never resolve to "anyone may see it". Only a future
    /// or damaged schema can produce one — `recordPendingDelete` takes a non-optional owner.
    func testAnUnattributableTombstoneIsProtectedButNeverShown() {
        let env = makeEnvironment()
        env.deletes.save(
            PendingDocumentDelete(
                documentID: serverID, requestedAt: Date(), serverOrigin: origin, ownerUserID: nil))
        let relaunched = makeEnvironment(sharing: env.defaults)

        XCTAssertTrue(relaunched.coordinator.isPendingDelete(documentID: serverID))
        XCTAssertFalse(relaunched.coordinator.isListablePendingDelete(documentID: serverID, currentUserID: user))
    }

    // MARK: - The sync pass leaves a tombstoned document alone

    /// The draft of a document queued for deletion is the undo's only payload — whatever the
    /// user typed before deciding. The pass must neither push it (racing our own DELETE) nor
    /// mark it failed on the 404 a queued deletion actually predicts.
    func testATombstonedDraftIsNeitherFetchedNorMarkedFailed() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubGoneServer(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(
            log.count(ofMethod: "GET", urlContaining: serverID.uuidString.lowercased()), 0,
            "nothing is asked about a document being deleted")
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: serverID.uuidString.lowercased()), 0)
        XCTAssertEqual(
            env.drafts.draft(for: serverID)?.markdown, "the user's only copy",
            "and the undo still has something to restore")
        XCTAssertEqual(env.coordinator.state(for: serverID), .idle)
    }

    /// The same protection must survive an undo: once the tombstone is gone the document is
    /// an ordinary one again, and the pass resumes exactly as it would have.
    func testUndoingADeletionLetsTheDraftSyncAgain() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubGoneServer(log: log)
        await env.coordinator.syncPendingDrafts()
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: serverID.uuidString.lowercased()), 0)

        env.coordinator.cancelPendingDelete(documentID: serverID)
        await env.coordinator.syncPendingDrafts()

        XCTAssertGreaterThan(
            log.count(ofMethod: "GET", urlContaining: serverID.uuidString.lowercased()), 0,
            "the document is reconciled again")
    }

    /// A legacy (baseline-less) draft routes to rule 3 (`.discardServerWins`), which records a
    /// conflict. A tombstoned draft must be skipped without stamping a conflict either.
    func testLegacyStaleTombstonedDraftNeverRecordsAConflict() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Doc", markdown: "legacy body",
                updatedAt: Date(timeIntervalSince1970: 1_000)))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubGoneServer(log: log)

        await env.coordinator.recoverDrafts()

        XCTAssertEqual(env.drafts.draft(for: serverID)?.markdown, "legacy body")
        XCTAssertNil(env.coordinator.conflict(for: serverID))
        XCTAssertEqual(env.coordinator.state(for: serverID), .idle)
    }

    /// A conflict recorded before the deletion was queued parks the save. Nothing must
    /// release it while the tombstone stands — the pass skips conflicted drafts already, and
    /// the tombstone keeps the whole document out of the pass regardless.
    func testAConflictedTombstonedDraftKeepsItsHeldSave() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordConflict(documentID: serverID, serverUpdatedAt: Date())
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubGoneServer(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: serverID.uuidString.lowercased()), 0)
        XCTAssertNotNil(env.drafts.draft(for: serverID), "and the body is still there for the undo")
    }

    // MARK: - The create pass leaves a tombstoned document alone

    /// **The resurrection guard.** Past the skip, `replayCreate` resumes: it GETs
    /// `formatted-content` on the checkpointed server id, reads the 404 a queued deletion
    /// predicts as "the document is gone", clears the checkpoint — and the next pass re-POSTs
    /// the document from its draft. The user's deletion would reliably undo itself.
    func testACheckpointedRecordWhoseServerIDIsTombstonedNeverResumes() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(title: "Doomed", parentID: nil, ownerUserID: user)
        var checkpointed = env.coordinator.pendingCreateForTesting(localID: local.id)!
        checkpointed.syncedServerID = serverID
        checkpointed.postedTitle = "Doomed"
        env.coordinator.savePendingCreateForTesting(checkpointed)
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubGoneServer(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.methods.filter { $0 == "POST" }.count, 0, "nothing is re-created")
        XCTAssertEqual(
            log.count(ofMethod: "GET", urlContaining: serverID.uuidString.lowercased()), 0,
            "and the resume never even asks")
        XCTAssertEqual(
            env.creates.create(for: local.id)?.syncedServerID, serverID,
            "the checkpoint stands, so nothing can read the 404 as 'start over'")
    }

    /// A parent queued for deletion is a **real** server document, so `POST
    /// documents/{serverID}/children/` would succeed — filing a brand-new sub-page into a
    /// document that is about to be deleted, to be orphaned or taken down with it.
    func testAChildOfATombstonedParentIsNeverPosted() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let child = env.coordinator.createLocalDocument(title: "Child", parentID: serverID, ownerUserID: user)
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubGoneServer(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "/children/"), 0)
        XCTAssertNotNil(env.creates.create(for: child.id), "it waits rather than being lost")
    }

    // MARK: - The replay

    func testAQueuedDeletionIsSentAndEveryLocalTraceGoes() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.lists.saveRecentDocuments([documentFixture(serverID), documentFixture(otherServerID)])
        env.children.save([documentFixture(serverID)], for: otherServerID)
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(
            log.count(ofMethod: "DELETE", urlContaining: "documents/\(serverID.uuidString.lowercased())/"), 1)
        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID), "the tombstone is discharged")
        XCTAssertNil(env.drafts.draft(for: serverID))
        XCTAssertEqual(env.lists.loadRecentDocuments()?.map(\.id), [otherServerID], "gone from the list cache")
        XCTAssertEqual(
            env.children.children(for: otherServerID)?.map(\.id), [],
            "and from its ghost under another parent")
    }

    /// The deletion runs before the create and sync passes, so those simply find nothing
    /// rather than having to reason about a document that is about to go.
    ///
    /// Asserted on the **order** of the recorded requests, not on a count: the sync pass
    /// already skips a tombstoned draft, so a count-only assertion holds whichever way round
    /// the passes run and pins nothing.
    func testTheDeletePassRunsFirst() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        // A second, *un*-tombstoned document, so the sync pass has real work of its own and
        // its request actually lands in the log to be ordered against.
        env.drafts.save(draft(serverID))
        env.drafts.save(draft(otherServerID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)

        await env.coordinator.syncPendingDrafts()

        let methods = log.methods
        guard let deleteIndex = methods.firstIndex(of: "DELETE") else {
            return XCTFail("the deletion was never sent")
        }
        let syncIndex = log.indexOfFirstRequest(method: "GET", urlContaining: "formatted-content")
        XCTAssertNotNil(syncIndex, "precondition: the sync pass had work of its own")
        XCTAssertLessThan(deleteIndex, syncIndex ?? 0, "deletions are sent before the sync pass runs")
    }

    /// A 404 is the *expected* second half of a completion torn by a crash, as well as what a
    /// co-author's delete looks like. Either way there is nothing left to delete.
    func testAnAlreadyDeletedDocumentCompletesLikeASuccess() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log, deleteStatus: 404)

        await env.coordinator.syncPendingDrafts()

        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID))
        XCTAssertNil(env.drafts.draft(for: serverID))
    }

    /// The crash window: a pass died between the DELETE landing and its cleanup, so the
    /// tombstone is still there with nothing left to clean up. Re-sending answers 404 and the
    /// completion finishes idempotently — which is what makes "tombstone removed last" safe.
    func testACompletionTornByACrashFinishesOnTheNextPass() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log, deleteStatus: 404)

        await env.coordinator.syncPendingDrafts()

        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID))
        XCTAssertNil(
            env.deletes.pendingDelete(for: serverID, serverOrigin: origin, ownerUserID: user),
            "and off disk, so no pass retries it")
    }

    /// Terminal, and the one outcome that gives the document back: this session may not make
    /// the deletion at all, so retrying forever would strike the row through for good.
    func testAForbiddenDeletionDropsTheTombstoneAndKeepsLocalData() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log, deleteStatus: 403)

        await env.coordinator.syncPendingDrafts()

        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID), "no longer struck through")
        XCTAssertEqual(env.drafts.draft(for: serverID)?.markdown, "the user's only copy", "and nothing was lost")
    }

    func testATransportFailureKeepsTheTombstoneForALaterPass() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log, deleteError: URLError(.notConnectedToInternet))

        await env.coordinator.syncPendingDrafts()

        XCTAssertTrue(env.coordinator.isPendingDelete(documentID: serverID))
        XCTAssertNotNil(env.drafts.draft(for: serverID))
    }

    /// A server error, a rate limit and an expired session all keep the tombstone — the last
    /// because the re-login sheet is already up and the deletion is still owed afterwards.
    func testServerFailuresAndAnExpiredSessionKeepTheTombstone() async {
        for status in [500, 429, 401] {
            let log = RequestRecorder()
            let env = makeEnvironment()
            env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
            stubDeletePipeline(log: log, deleteStatus: status)

            await env.coordinator.syncPendingDrafts()

            XCTAssertTrue(env.coordinator.isPendingDelete(documentID: serverID), "kept for \(status)")
            MockURLProtocol.reset()
        }
    }

    /// `.routeNotFound` says something about the *server*, not about this document — a
    /// reverse proxy answering HTML for a path it swallowed must not read as "already gone".
    func testARouteNotFoundKeepsTheTombstone() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let userBody = Data(#"{"id": "11111111-1111-4111-8111-111111111111", "email": "a@example.org"}"#.utf8)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            if request.httpMethod == "GET", request.url?.absoluteString.hasSuffix("users/me/") == true {
                return .init(statusCode: 200, headers: [:], body: userBody, error: nil)
            }
            return .init(
                statusCode: 404, headers: ["Content-Type": "text/html; charset=utf-8"],
                body: Data("<html>Not Found</html>".utf8), error: nil)
        }

        await env.coordinator.syncPendingDrafts()

        XCTAssertTrue(env.coordinator.isPendingDelete(documentID: serverID))
    }

    /// Every record remover here defers to an open editor, and this one removes more than
    /// most — including, for a checkpointed record, the local subtree.
    func testAnOpenEditorDefersTheDeletion() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        env.coordinator.retainOpenEditor(documentID: serverID)
        stubDeletePipeline(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.methods.filter { $0 == "DELETE" }.count, 0)
        XCTAssertTrue(env.coordinator.isPendingDelete(documentID: serverID))
    }

    /// And closing that editor is the moment the deferral clears — on iPad the designed
    /// completion path, since the editor is a persistent detail column.
    func testClosingThatEditorKicksTheFunnel() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        env.coordinator.retainOpenEditor(documentID: serverID)
        stubDeletePipeline(log: log)
        await env.coordinator.syncPendingDrafts()

        env.coordinator.releaseOpenEditor(documentID: serverID)

        await waitUntil { log.methods.filter { $0 == "DELETE" }.count == 1 }
        await waitUntil { !env.coordinator.isPendingDelete(documentID: serverID) }
    }

    /// Deleting a *checkpointed* record means deleting the server document it was migrating
    /// onto, so its whole local subtree goes with it — the sub-pages the server has never
    /// seen have nowhere left to be filed.
    func testCompletingACheckpointedTombstoneCascadesTheLocalSubtree() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let parent = env.coordinator.createLocalDocument(title: "Parent", parentID: nil, ownerUserID: user)
        let child = env.coordinator.createLocalDocument(title: "Child", parentID: parent.id, ownerUserID: user)
        var checkpointed = env.coordinator.pendingCreateForTesting(localID: parent.id)!
        checkpointed.syncedServerID = serverID
        checkpointed.postedTitle = "Parent"
        env.coordinator.savePendingCreateForTesting(checkpointed)
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertNil(env.creates.create(for: parent.id), "the record goes")
        XCTAssertNil(env.creates.create(for: child.id), "and its sub-page with it")
        XCTAssertNil(env.drafts.draft(for: child.id), "including that sub-page's body")
        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID))
    }

    /// Deleting a checkpointed converted page by its server id must also discard the local
    /// replica and queued native photos filed under the local id; left behind, the replica and
    /// photo bytes stay protected forever and a native photo can try to upload against the local id.
    func testCompletingACheckpointedTombstoneDiscardsItsLocalReplicaAndPhotos() async throws {
        let log = RequestRecorder()
        let env = makeEnvironment()
        SignedInUserStore(userDefaults: env.defaults).remember(user)
        let local = env.coordinator.createLocalDocument(title: "Converted", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(serverOrigin: origin, ownerUserID: user, org: "docs", documentID: local.id)
        let manifest = try env.coordinator.replicaStore.create(for: localScope, checkpoint: Data([0, 0]))
        env.drafts.save(
            PendingDraft(
                documentID: local.id, title: "Converted", markdown: "", updatedAt: Date(),
                replica: ReplicaDraftReference(manifest: manifest, markdown: "")))
        let photoID = UUID(uuidString: "88888888-8888-4888-8888-888888888888")!
        env.attachments.saveData(Data([0xFF, 0xD8, 0xFF]), for: photoID)
        env.attachments.save(
            PendingAttachment(
                localID: photoID, documentID: local.id, createdAt: Date(), serverOrigin: origin,
                ownerUserID: user,
                native: NativeMediaTarget(
                    org: "docs", blockID: photoID.uuidString.lowercased(),
                    slot: MediaBlock.Slot(node: "image", url: ""),
                    fileName: "photo.jpg", contentType: "image/jpeg")))
        var checkpointed = try XCTUnwrap(env.coordinator.pendingCreateForTesting(localID: local.id))
        checkpointed.syncedServerID = serverID
        checkpointed.postedTitle = "Converted"
        env.coordinator.savePendingCreateForTesting(checkpointed)

        let relaunched = makeEnvironment(sharing: env.defaults)
        relaunched.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNil(
            try relaunched.coordinator.replicaStore.manifest(for: localScope),
            "the local replica manifest is gone")
        XCTAssertNil(relaunched.attachments.attachment(for: photoID), "the queued photo record is gone")
        XCTAssertNil(relaunched.attachments.data(for: photoID), "and its bytes are gone")
        XCTAssertNil(relaunched.creates.create(for: local.id))
        XCTAssertFalse(relaunched.coordinator.isPendingDelete(documentID: serverID))
    }

    /// When the local replica's removal fails (`discardNativeReplica` answers false), the checkpointed delete
    /// keeps the local draft — and so must keep the queued photo it names.
    func testACheckpointedTombstoneKeepsThePhotosWhenItsReplicaIsKept() async throws {
        let log = RequestRecorder()
        let env = makeEnvironment()
        SignedInUserStore(userDefaults: env.defaults).remember(user)
        let local = env.coordinator.createLocalDocument(title: "Converted", parentID: nil, ownerUserID: user)
        let localScope = ReplicaScope(serverOrigin: origin, ownerUserID: user, org: "docs", documentID: local.id)
        let manifest = try env.coordinator.replicaStore.create(for: localScope, checkpoint: Data([0, 0]))
        env.drafts.save(
            PendingDraft(
                documentID: local.id, title: "Converted", markdown: "", updatedAt: Date(),
                replica: ReplicaDraftReference(manifest: manifest, markdown: "")))
        let photoID = UUID(uuidString: "88888888-8888-4888-8888-888888888888")!
        env.attachments.saveData(Data([0xFF, 0xD8, 0xFF]), for: photoID)
        env.attachments.save(
            PendingAttachment(
                localID: photoID, documentID: local.id, createdAt: Date(), serverOrigin: origin,
                ownerUserID: user,
                native: NativeMediaTarget(
                    org: "docs", blockID: photoID.uuidString.lowercased(),
                    slot: MediaBlock.Slot(node: "image", url: ""),
                    fileName: "photo.jpg", contentType: "image/jpeg")))
        var checkpointed = try XCTUnwrap(env.coordinator.pendingCreateForTesting(localID: local.id))
        checkpointed.syncedServerID = serverID
        checkpointed.postedTitle = "Converted"
        env.coordinator.savePendingCreateForTesting(checkpointed)

        let relaunched = makeEnvironment(sharing: env.defaults) { operation, _ in
            if operation == .remove { throw ReplicaStoreError.corrupt }
        }
        relaunched.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertNotNil(relaunched.drafts.draft(for: local.id), "the draft stays with its kept replica")
        XCTAssertNotNil(relaunched.attachments.attachment(for: photoID), "and so does its queued photo")
        XCTAssertEqual(relaunched.attachments.data(for: photoID), Data([0xFF, 0xD8, 0xFF]))
    }

    /// The pass authorises on a live `/users/me/` but reads drafts through the stored identity;
    /// while that is unknown (an unconfirmed handover) it must change nothing.
    func testAPassWithNoKnownAccountSendsAndRemovesNothing() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)
        SignedInUserStore(userDefaults: env.defaults).clear()

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.count(ofMethod: "DELETE"), 0)
        XCTAssertTrue(env.coordinator.isPendingDelete(documentID: serverID), "the tombstone waits")
        SignedInUserStore(userDefaults: env.defaults).remember(user)
        XCTAssertEqual(env.drafts.draft(for: serverID)?.markdown, "the user's only copy")
    }

    /// Another account signing in while the DELETE is on the wire: the completion would remove
    /// *that* account's draft and cached body. It waits for the owner's next pass instead.
    func testAnAccountSwitchDuringTheRequestCompletesNothing() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let deleteGate = MockURLProtocol.ResponseGate()
        stubDeletePipeline(log: log, releasedBy: deleteGate)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        let signedIn = SignedInUserStore(userDefaults: env.defaults)
        signedIn.clear()
        signedIn.remember(otherUser)
        env.drafts.save(
            PendingDraft(documentID: serverID, title: "Doc", markdown: "the other account's", updatedAt: Date()))
        deleteGate.open()
        await pass.value

        XCTAssertTrue(
            env.coordinator.hasPendingDeleteOnAnyServer(documentID: serverID),
            "completed by the owner's pass")
        XCTAssertFalse(
            env.coordinator.isPendingDelete(documentID: serverID),
            "owner's tombstone does not block the newly signed-in account")
        XCTAssertEqual(env.drafts.draft(for: serverID)?.markdown, "the other account's")
        signedIn.clear()
        signedIn.remember(user)
        XCTAssertTrue(env.coordinator.isPendingDelete(documentID: serverID), "still pending for the owner")
        XCTAssertEqual(env.drafts.draft(for: serverID)?.markdown, "the user's only copy")
    }

    /// A 403 that arrives after another account signed in says nothing about the owner's right
    /// to delete: the tombstone must survive, since dropping it is irreversible.
    func testAForbiddenAnswerAfterAnAccountSwitchKeepsTheTombstone() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let deleteGate = MockURLProtocol.ResponseGate()
        stubDeletePipeline(log: log, deleteStatus: 403, releasedBy: deleteGate)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        let signedIn = SignedInUserStore(userDefaults: env.defaults)
        signedIn.clear()
        signedIn.remember(otherUser)
        deleteGate.open()
        await pass.value

        XCTAssertTrue(env.coordinator.hasPendingDeleteOnAnyServer(documentID: serverID))
        XCTAssertNotNil(env.deletes.pendingDelete(for: serverID, serverOrigin: origin, ownerUserID: user))
        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID))
    }

    /// The pass is bound to the sign-in generation it started in: once a login has begun writing
    /// new cookies, nothing is sent under them.
    func testAPassWhoseSignInChangedSendsNothing() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)
        env.coordinator.signInIsCurrent = { { false } }

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.count(ofMethod: "DELETE"), 0)
        XCTAssertTrue(env.coordinator.isPendingDelete(documentID: serverID))
    }

    /// Another account deleting a shared server document whose DELETE 404s for it (read as done)
    /// must not take this account's checkpointed create record with it.
    func testAnotherAccountsDeletionLeavesThisAccountsCheckpointedRecord() throws {
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(title: "Local", parentID: nil, ownerUserID: user)
        var record = try XCTUnwrap(env.creates.create(for: local.id))
        record.syncedServerID = serverID
        env.creates.save(record)
        let relaunched = makeEnvironment(sharing: env.defaults)
        let signedIn = SignedInUserStore(userDefaults: env.defaults)
        signedIn.clear()
        signedIn.remember(otherUser)

        relaunched.coordinator.completeImmediateDelete(documentID: serverID)

        XCTAssertNotNil(relaunched.creates.create(for: local.id))
        signedIn.clear()
        signedIn.remember(user)
        XCTAssertNotNil(relaunched.drafts.draft(for: local.id))
    }

    /// The undo is one request wide and can lose — but it must never lose the user's *work*.
    /// The document simply reads as deleted by someone else at the next fetch.
    func testAnUndoDuringTheRequestKeepsEveryLocalTrace() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let deleteGate = MockURLProtocol.ResponseGate()
        stubDeletePipeline(log: log, releasedBy: deleteGate)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        // Pin the order: undo only once the DELETE has actually reached the stub, or this
        // would be testing the plain "cancelled before the pass looked" path instead.
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        coordinator.cancelPendingDelete(documentID: serverID)
        deleteGate.open()
        await pass.value

        XCTAssertEqual(
            env.drafts.draft(for: serverID)?.markdown, "the user's only copy",
            "the request was lost, the work was not")
        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID))
    }

    /// **The undo race must not strand the user's text on a dead id.** The DELETE lands, the
    /// undo arrives too late — and then, *in the same pass*, `runSyncPass` finds a draft whose
    /// document now 404s, with the tombstone gone so none of its suppressions apply, and marks
    /// it failed under a dead id that can never sync. The user pressed "keep this document".
    ///
    /// The fix keeps the work by re-minting the document as a locally-created one, which is the
    /// honest reading of the undo: the server copy is gone, so the way to keep the content is to
    /// create it again. The checkpointed path already did exactly this via its start-over.
    func testAnUndoThatLosesTheRaceKeepsTheUsersTextAsALocalDocument() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID, markdown: "the user's only copy"))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let deleteGate = MockURLProtocol.ResponseGate()
        stubDeleteThenGone(log: log, releasedBy: deleteGate)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        coordinator.cancelPendingDelete(documentID: serverID)
        deleteGate.open()
        await pass.value

        let bodies = env.drafts.allDrafts().map(\.markdown)
        XCTAssertTrue(
            bodies.contains("the user's only copy"),
            "the text survives somewhere — it is the only copy the user has")
        let revived = env.creates.allCreates().first
        XCTAssertNotNil(revived, "and as a local document, so the replay can create it again")
        XCTAssertEqual(env.drafts.draft(for: revived!.localID)?.markdown, "the user's only copy")
        XCTAssertEqual(revived?.ownerUserID, user, "attributable, so it can actually be sent")
        XCTAssertNil(env.drafts.draft(for: serverID), "nothing is left under the dead id")
    }

    /// A native draft's Markdown is a lossy shadow, so the lost race never mints a classic
    /// document from it: the raw draft and replica stay under the dead id, where the raw
    /// replay never discards them on a 404, and no create record is written.
    func testAnUndoThatLosesTheRaceNeverRevivesANativeDraftFromItsShadow() async throws {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let scope = ReplicaScope(serverOrigin: origin, ownerUserID: user, org: "docs", documentID: serverID)
        let manifest = try env.coordinator.replicaStore.create(for: scope, checkpoint: Data([0, 0]))
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Doc", markdown: "the user's only copy", updatedAt: Date(),
                replica: ReplicaDraftReference(manifest: manifest, markdown: "the user's only copy")))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let deleteGate = MockURLProtocol.ResponseGate()
        stubDeleteThenGone(log: log, releasedBy: deleteGate)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        coordinator.cancelPendingDelete(documentID: serverID)
        deleteGate.open()
        await pass.value

        XCTAssertNotNil(env.drafts.draft(for: serverID)?.replica, "the raw draft is kept")
        XCTAssertNotNil(try env.coordinator.replicaStore.restore(for: scope), "and so is its replica")
        XCTAssertTrue(env.creates.allCreates().isEmpty, "no classic document is minted from the shadow")
    }

    /// The send-side gate has two halves and they must bind **independently** — a test that
    /// varies origin and owner together still passes if one half is dropped.
    func testATombstoneFromThisOriginButAnotherAccountIsNeverSent() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        // Same origin as the coordinator; only the owner differs. The signed-in account has no
        // tombstone of its own, so anything sent here would be the other account's.
        env.deletes.save(
            PendingDocumentDelete(
                documentID: serverID, requestedAt: Date(), serverOrigin: origin, ownerUserID: otherUser))
        let relaunched = makeEnvironment(sharing: env.defaults)
        stubDeletePipeline(log: log)

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.methods.filter { $0 == "DELETE" }.count, 0, "the owner half of the gate binds")
        XCTAssertTrue(relaunched.coordinator.hasPendingDeleteOnAnyServer(documentID: serverID))
        XCTAssertFalse(relaunched.coordinator.isPendingDelete(documentID: serverID))
    }

    /// Nothing may PATCH a document whose deletion is queued. The screen that deleted it pops
    /// and every fresh editor is gated, but a **second, already-loaded** editor in another tab
    /// goes through neither — so the hold has to be in `enqueue` itself.
    func testASaveForATombstonedDocumentIsHeldRatherThanSent() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }

        env.coordinator.enqueue(documentID: serverID, title: "Doc", markdown: "typed after deleting")

        await waitAndConfirmNever { log.methods.contains("PATCH") }
        XCTAssertEqual(
            env.drafts.draft(for: serverID)?.markdown, "typed after deleting",
            "written ahead, so the keystrokes are on disk either way")
    }

    /// The undo **unwedges** the parked save — but does not send it. `runSyncPass` skips any
    /// document with a non-nil `queued` slot, so leaving it parked wedges the document out of
    /// the replay for good; sending it would be worse, a full overwrite with no reconciliation
    /// of content that can be days old (a tombstone survives launches). The draft is
    /// write-ahead, so clearing the slot simply hands the body back to the sync pass.
    func testUndoingUnwedgesTheHeldSaveWithoutPushingIt() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }
        env.coordinator.enqueue(documentID: serverID, title: "Doc", markdown: "typed after deleting")
        await waitAndConfirmNever { log.methods.contains("PATCH") }

        env.coordinator.cancelPendingDelete(documentID: serverID)

        XCTAssertNil(
            env.coordinator.pendingSave(documentID: serverID), "the slot is clear, so the pass can act")
        await waitAndConfirmNever { log.methods.contains("PATCH") }
        XCTAssertEqual(
            env.drafts.draft(for: serverID)?.markdown, "typed after deleting",
            "and the body is on disk for the pass to reconcile")
    }

    /// **The undo must not push over an unanswered conflict.** `releaseHeldSave` never carried
    /// the conflict check its two sibling paths to `start` do, because its only caller cleared
    /// the conflict on the line before — and the undo is a caller that does not. Releasing
    /// there full-overwrites the co-author's body with the pill still standing, which is the
    /// one thing this subsystem exists to prevent.
    func testUndoingNeverReleasesASaveHeldByAnUnansweredConflict() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordConflict(documentID: serverID, serverUpdatedAt: Date())
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }
        env.coordinator.enqueue(documentID: serverID, title: "Doc", markdown: "mine")

        env.coordinator.cancelPendingDelete(documentID: serverID)

        await waitAndConfirmNever { log.methods.contains("PATCH") }
        XCTAssertNotNil(
            env.coordinator.pendingSave(documentID: serverID),
            "still parked behind the conflict, which nobody has answered")
    }

    /// `.forbidden` is the *other* path that clears a tombstone, and owes the same unwedge —
    /// otherwise `runSyncPass` skips the document for good and the indicator promises a sync
    /// that will never come.
    func testAForbiddenDeletionUnwedgesTheSaveItsHoldParked() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        env.coordinator.enqueue(documentID: serverID, title: "Doc", markdown: "typed after deleting")
        stubDeletePipeline(log: log, deleteStatus: 403)

        await env.coordinator.syncPendingDrafts()

        // Unwedged means the pass stopped skipping it: `runSyncPass`, later in the same run,
        // fetched the document and reconciled the draft through `draftSyncDecision` — which is
        // exactly the path a stale body must take, rather than being fired off unchecked.
        XCTAssertGreaterThanOrEqual(
            log.count(ofMethod: "GET", urlContaining: "formatted-content"), 1,
            "the sync pass is looking at it again")
    }

    /// The checkpointed revive branch purges the dead server id's caches, so it must announce
    /// too — every list still holds the row in memory, where the tombstone's removal has just
    /// **un-struck** it. Sharper here than elsewhere: clearing the checkpoint re-arms the local
    /// listing, so without this the user sees two rows for one document.
    func testTheCheckpointedReviveAnnouncesTheDeadServerID() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let announcements = Announcements()
        env.coordinator.observeDocumentDeleted(announcements) { announcements.ids.append($0) }
        let local = env.coordinator.createLocalDocument(title: "Doomed", parentID: nil, ownerUserID: user)
        var checkpointed = env.coordinator.pendingCreateForTesting(localID: local.id)!
        checkpointed.syncedServerID = serverID
        checkpointed.postedTitle = "Doomed"
        env.coordinator.savePendingCreateForTesting(checkpointed)
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let deleteGate = MockURLProtocol.ResponseGate()
        stubDeleteThenGone(log: log, releasedBy: deleteGate)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        coordinator.cancelPendingDelete(documentID: serverID)
        deleteGate.open()
        await pass.value

        XCTAssertEqual(announcements.ids, [serverID])
    }

    /// The mirror of the pending-create rule: `releaseHeldSave` is one of the two paths that
    /// reach `start` without passing `enqueue`'s hold, and the editor clears conflicts from
    /// five places — so a conflict resolved while a deletion is queued must not break the hold.
    func testResolvingAConflictNeverReleasesASaveForATombstonedDocument() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.coordinator.recordConflict(documentID: serverID, serverUpdatedAt: Date())
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }
        env.coordinator.enqueue(documentID: serverID, title: "Doc", markdown: "typed after deleting")

        env.coordinator.clearResolvedConflict(documentID: serverID)

        await waitAndConfirmNever { log.methods.contains("PATCH") }
        XCTAssertNotNil(
            env.coordinator.pendingSave(documentID: serverID), "kept parked, not dropped")
    }

    /// **Unknown tombstones must not disarm the resurrection guard.** With the store
    /// undecodable every suppression is silently off, and the one that matters is the resume's
    /// **start-over**: a checkpointed record whose DELETE landed in a pass that died before its
    /// cleanup would read the 404 as "gone", clear its checkpoint, and re-POST the document
    /// under a new id — which no later launch can undo.
    ///
    /// Only that branch waits, not the whole resume: nothing clears the quarantine, so
    /// withholding the resume outright would strand every checkpointed record on the install
    /// permanently — body safe on disk, server document empty, no recovery short of reinstall.
    func testAnUnreadableDeleteStoreWithholdsTheStartOver() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(title: "Doomed", parentID: nil, ownerUserID: user)
        var checkpointed = env.coordinator.pendingCreateForTesting(localID: local.id)!
        checkpointed.syncedServerID = serverID
        checkpointed.postedTitle = "Doomed"
        env.coordinator.savePendingCreateForTesting(checkpointed)
        env.defaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.pendingDeletes")
        let relaunched = makeEnvironment(sharing: env.defaults)
        stubGoneServer(log: log)

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.methods.filter { $0 == "POST" }.count, 0, "nothing is re-created")
        XCTAssertEqual(
            relaunched.creates.create(for: local.id)?.syncedServerID, serverID,
            "the checkpoint stands rather than being cleared by an unverifiable 404")
    }

    /// The 404/403 refusal's sibling guard. With the tombstones undecodable `isPendingDelete`
    /// answers false for every tombstoned document, so a 404 caused by the app's own DELETE
    /// would otherwise mark the draft failed while its deletion is unknown.
    func testAnUnreadableDeleteStoreSuppresses404FailureStamping() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID, markdown: "the user's only copy"))
        env.defaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.pendingDeletes")
        let relaunched = makeEnvironment(sharing: env.defaults)
        stubGoneServer(log: log)

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertEqual(
            env.drafts.draft(for: serverID)?.markdown, "the user's only copy",
            "unknown tombstones must keep the draft untouched")
        XCTAssertEqual(
            relaunched.coordinator.state(for: serverID), .idle,
            "and must skip without marking the draft failed")
    }

    /// The `.discardServerWins` branch's sibling guard. With the tombstones undecodable
    /// `isPendingDelete` answers false for every tombstoned document, so a stale legacy draft
    /// belonging to an unknown deletion must skip without recording a conflict.
    func testAnUnreadableDeleteStoreSuppressesLegacyConflictRecordingToo() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        // Baseline-less and far older than the server → rule 3 answers `.discardServerWins`.
        env.drafts.save(
            PendingDraft(
                documentID: serverID, title: "Doc", markdown: "legacy body",
                updatedAt: Date(timeIntervalSince1970: 1), baseline: nil))
        env.defaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.pendingDeletes")
        let relaunched = makeEnvironment(sharing: env.defaults)
        let id = serverID.uuidString.lowercased()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(
                statusCode: 200, headers: [:],
                body: Data(
                    """
                    {"id": "\(id)", "title": "Server copy", "content": "# Server moved on",
                     "created_at": "2026-03-01T12:00:00Z", "updated_at": "2030-01-01T00:00:00Z"}
                    """.utf8), error: nil)
        }

        await relaunched.coordinator.syncPendingDrafts()

        XCTAssertGreaterThan(
            log.count(ofMethod: "GET", urlContaining: "formatted-content"), 0,
            "the pass must actually reach the decision — otherwise this proves nothing")
        XCTAssertEqual(
            env.drafts.draft(for: serverID)?.markdown, "legacy body",
            "unknown tombstones must keep the draft untouched")
        XCTAssertNil(
            relaunched.coordinator.conflict(for: serverID),
            "unknown tombstones must skip without recording a conflict")
        XCTAssertEqual(relaunched.coordinator.state(for: serverID), .idle)
    }

    /// A landed deletion tells the lists, so a row already on screen leaves rather than
    /// **un-striking** back into looking like a live document — which reads as "my deletion
    /// was cancelled", the opposite of what happened.
    func testCompletingADeletionAnnouncesIt() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let announcements = Announcements()
        env.coordinator.observeDocumentDeleted(announcements) { announcements.ids.append($0) }
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(announcements.ids, [serverID])
    }

    /// The coordinator is app-scoped and outlives every screen, so a strong closure per
    /// observer would accumulate one entry for every document ever opened. A dead observer is
    /// dropped rather than merely skipped.
    func testADeadObserverIsDroppedRatherThanKeptForever() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        var liveCalls = 0
        let live = Announcements()
        env.coordinator.observeDocumentDeleted(live) { _ in liveCalls += 1 }
        // Registered, then released before anything is announced.
        do {
            let transient = Announcements()
            env.coordinator.observeDocumentDeleted(transient) { _ in
                XCTFail("a deallocated observer must never be called")
            }
        }
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(liveCalls, 1, "the live observer still hears about it")
        XCTAssertEqual(
            env.coordinator.documentDeletedObserverCountForTesting, 1,
            "and the dead one is gone, not merely skipped")
    }

    /// The `.forbidden` refusal must **not** announce: the document is still there, and the
    /// row it restores is a real one.
    func testAForbiddenDeletionAnnouncesNothing() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let announcements = Announcements()
        env.coordinator.observeDocumentDeleted(announcements) { announcements.ids.append($0) }
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        stubDeletePipeline(log: log, deleteStatus: 403)

        await env.coordinator.syncPendingDrafts()

        XCTAssertTrue(announcements.ids.isEmpty)
    }

    /// The undo-loses-the-race path for a **checkpointed** record, where the body is not where
    /// the revive looks for it: the tombstone names `syncedServerID`, but the draft is still
    /// under the record's `localID` until the migration moves it. Reviving from the server id
    /// finds nothing, and the purge that follows cascades the record's local subtree — taking
    /// the only copy of the body with it.
    func testAnUndoThatLosesTheRaceKeepsACheckpointedRecordsBody() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        let local = env.coordinator.createLocalDocument(title: "Doomed", parentID: nil, ownerUserID: user)
        env.drafts.save(
            PendingDraft(documentID: local.id, title: "Doomed", markdown: "typed offline", updatedAt: Date()))
        var checkpointed = env.coordinator.pendingCreateForTesting(localID: local.id)!
        checkpointed.syncedServerID = serverID
        checkpointed.postedTitle = "Doomed"
        env.coordinator.savePendingCreateForTesting(checkpointed)
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let deleteGate = MockURLProtocol.ResponseGate()
        stubDeleteThenGone(log: log, releasedBy: deleteGate)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        coordinator.cancelPendingDelete(documentID: serverID)
        deleteGate.open()
        await pass.value

        XCTAssertTrue(
            env.drafts.allDrafts().map(\.markdown).contains("typed offline"),
            "the body survives — it is the only copy the user has")
        let record = env.creates.allCreates().first
        XCTAssertNotNil(record, "and a record still exists to send it")
        XCTAssertNil(
            record?.syncedServerID,
            "un-checkpointed, so the create replay POSTs it fresh rather than resuming onto a dead id")
    }

    /// **The revive runs even with an editor open on the dying id**, unlike every other record
    /// remover here. Deferring is unsafe: the tombstone is already gone, so `runSyncPass` later
    /// in the same pass marks the draft failed under a dead id — and a relaunch never
    /// reconsiders the revive, since `openEditors` is empty and so is the tombstone. Carrying
    /// the body to a new local document wins over preserving the dead screen's backing.
    func testTheReviveRunsEvenWithAnEditorOpenOnTheDyingID() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        env.drafts.save(draft(serverID, markdown: "the user's only copy"))
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let deleteGate = MockURLProtocol.ResponseGate()
        stubDeleteThenGone(log: log, releasedBy: deleteGate)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        // Both acquired *during* the request: the pre-send guard has already run, so this is
        // the post-await re-check and nothing else.
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        coordinator.retainOpenEditor(documentID: serverID)
        coordinator.cancelPendingDelete(documentID: serverID)
        deleteGate.open()
        await pass.value

        let revived = env.creates.allCreates().first
        XCTAssertNotNil(revived, "the body was carried to a document that can actually be sent")
        XCTAssertEqual(env.drafts.draft(for: revived!.localID)?.markdown, "the user's only copy")
        XCTAssertNil(env.drafts.draft(for: serverID), "nothing is left failing under the dead id")
    }

    /// A foreign tombstone is never sent — and, because the gate is checked before the
    /// request, never *completed* either. Sending under this session's cookies would very
    /// likely take DRF's 403-as-404, which the ladder reads as "already deleted".
    func testAForeignTombstoneIsNeitherSentNorCompleted() async {
        let log = RequestRecorder()
        let elsewhere = makeEnvironment(serverOrigin: "https://other.example.org")
        elsewhere.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: otherUser)
        let env = makeEnvironment(sharing: elsewhere.defaults)
        env.drafts.save(draft(serverID))
        stubDeletePipeline(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.methods.filter { $0 == "DELETE" }.count, 0)
        XCTAssertTrue(
            env.coordinator.hasPendingDeleteOnAnyServer(documentID: serverID),
            "still owed to its own session")
        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: serverID))
        XCTAssertNotNil(env.drafts.draft(for: serverID))
    }

    /// Another server's or another account's tombstone for the same document id must not block
    /// moves, pins, or saves on this session.
    func testForeignServerAndOtherAccountTombstonesDoNotBlockMovePinOrSave() async {
        let log = RequestRecorder()
        let envA = makeEnvironment()
        envA.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)

        // 1. Server B, same user, same document id.
        let envB = makeEnvironment(sharing: envA.defaults, serverOrigin: "https://other.example.org")
        XCTAssertFalse(envB.coordinator.isPendingDelete(documentID: serverID))
        XCTAssertTrue(envB.coordinator.hasPendingDeleteOnAnyServer(documentID: serverID))

        let localB = envB.coordinator.createLocalDocument(title: "Child B", parentID: nil, ownerUserID: user)
        XCTAssertTrue(
            envB.coordinator.moveLocalDocument(documentID: localB.id, newParentID: serverID),
            "Server A's tombstone must not block filing a local doc under Server B's document")

        let actionsB = DocumentActions(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            saveCoordinator: envB.coordinator, signedInUser: SignedInUserStore(userDefaults: envB.defaults))
        let pinOutcomeB = await actionsB.setFavorite(documentID: serverID, isFavorite: true, isOffline: true)
        guard case .queued(isFavorite: true) = pinOutcomeB else {
            return XCTFail("Server A's tombstone must not block pinning on Server B: \(pinOutcomeB)")
        }

        let docID = serverID
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let body: Data
            if request.url?.path.contains("move") == true {
                body = Data("{}".utf8)
            } else {
                body = Data(
                    """
                    {"id":"\(docID.uuidString.lowercased())","title":"B","content":"",\
                    "abilities":{},"link_reach":"restricted","link_role":"reader","depth":1,\
                    "numchild":0,"path":"0001","created_at":"2026-08-01T10:00:00Z",\
                    "updated_at":"2026-08-01T10:00:00Z"}
                    """.utf8)
            }
            return .init(statusCode: 200, headers: [:], body: body, error: nil)
        }
        let moveOutcomeB = await actionsB.move(
            documentID: serverID, row: nil, to: .under(parentID: otherServerID))
        guard case .moved = moveOutcomeB else {
            return XCTFail("Server A's tombstone must not block moving on Server B: \(moveOutcomeB)")
        }

        envB.coordinator.enqueue(documentID: serverID, title: "B", markdown: "edited on B")
        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "documents/\(self.serverID.uuidString.lowercased())/") > 0
        }

        // 2. Server A, Account B, same document id.
        let signedIn = SignedInUserStore(userDefaults: envA.defaults)
        signedIn.clear()
        signedIn.remember(otherUser)
        XCTAssertFalse(envA.coordinator.isPendingDelete(documentID: serverID))
        let actionsAccountB = DocumentActions(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            saveCoordinator: envA.coordinator, signedInUser: signedIn)
        let pinOutcomeAccountB = await actionsAccountB.setFavorite(
            documentID: serverID, isFavorite: true, isOffline: true)
        guard case .queued(isFavorite: true) = pinOutcomeAccountB else {
            return XCTFail("Account A's tombstone must not block Account B's pin: \(pinOutcomeAccountB)")
        }
    }

    /// Deleting or inspecting a local document id from another server (even with the same userID)
    /// or another account must never leak its checkpointed serverID, send a DELETE, or discard
    /// the owner's create record or children.
    func testDeletingLocalIDOnAnotherServerOrAccountNeverTouchesOwnerCreateOrSubtree() async throws {
        let log = RequestRecorder()
        let envA = makeEnvironment()
        let parent = envA.coordinator.createLocalDocument(title: "Parent", parentID: nil, ownerUserID: user)
        let child = envA.coordinator.createLocalDocument(title: "Child", parentID: parent.id, ownerUserID: user)
        var record = try XCTUnwrap(envA.creates.create(for: parent.id))
        record.syncedServerID = serverID
        envA.creates.save(record)

        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 404, headers: [:], body: Data(), error: nil)
        }

        // Server B with the SAME userID.
        let envB = makeEnvironment(sharing: envA.defaults, serverOrigin: "https://other.example.org")
        XCTAssertNil(envB.coordinator.syncedServerID(forLocalID: parent.id))
        XCTAssertNil(envB.coordinator.pendingCreateParentID(forLocalID: child.id))
        XCTAssertFalse(envB.coordinator.hasPendingLocalChildren(documentID: parent.id))
        let actionsB = DocumentActions(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            saveCoordinator: envB.coordinator, signedInUser: SignedInUserStore(userDefaults: envB.defaults))
        _ = await actionsB.delete(documentID: parent.id)

        XCTAssertEqual(log.count(ofMethod: "DELETE"), 0, "must not send Server A's syncedServerID to Server B")
        XCTAssertNotNil(envA.creates.create(for: parent.id), "Server A's parent create survives")
        XCTAssertNotNil(envA.creates.create(for: child.id), "Server A's child create survives")

        // Server A under Account B.
        let signedIn = SignedInUserStore(userDefaults: envA.defaults)
        signedIn.clear()
        signedIn.remember(otherUser)
        let relaunchedA = makeEnvironment(sharing: envA.defaults)
        XCTAssertNil(relaunchedA.coordinator.syncedServerID(forLocalID: parent.id))
        XCTAssertNil(relaunchedA.coordinator.pendingCreateParentID(forLocalID: child.id))
        XCTAssertFalse(relaunchedA.coordinator.hasPendingLocalChildren(documentID: parent.id))
        let actionsAccountB = DocumentActions(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            saveCoordinator: relaunchedA.coordinator, signedInUser: signedIn)
        _ = await actionsAccountB.delete(documentID: parent.id)

        XCTAssertEqual(log.count(ofMethod: "DELETE"), 0, "must not send Account A's syncedServerID under Account B")
        XCTAssertNotNil(envA.creates.create(for: parent.id), "Account A's parent create survives")
        XCTAssertNotNil(envA.creates.create(for: child.id), "Account A's child create survives")
    }

    /// Standalone `syncPendingPins()` must bind `signInIsCurrent` so a cookie handover cannot
    /// send the previous account's pin under the new account's cookies.
    func testStandaloneSyncPendingPinsRespectsSignInCurrency() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        XCTAssertTrue(
            env.coordinator.pins.queue(
                documentID: serverID, isPinned: true, row: nil, ownerUserID: user))
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data(), error: nil)
        }
        env.coordinator.signInIsCurrent = { { false } }

        await env.coordinator.syncPendingPins()

        XCTAssertEqual(log.methods.count, 0, "stale sign-in generation must send no pin requests")
        XCTAssertEqual(env.coordinator.pins.desiredValue(for: serverID, fallback: false, ownerUserID: user), true)
    }

    /// The cheap gate: a pass with nothing this session could send costs no round trip at
    /// all, so the funnel's other triggers stay free.
    func testAPassWithNothingToSendCostsNoRequests() async {
        let log = RequestRecorder()
        let elsewhere = makeEnvironment(serverOrigin: "https://other.example.org")
        elsewhere.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: otherUser)
        let env = makeEnvironment(sharing: elsewhere.defaults)
        stubDeletePipeline(log: log)

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.methods.count, 0, "not even /users/me/")
    }

    /// And it is only *waiting*: undoing the deletion lets the sub-page replay normally, so
    /// the gate costs a pass rather than the document.
    func testUndoingTheParentsDeletionReleasesItsChild() async {
        let log = RequestRecorder()
        let env = makeEnvironment()
        _ = env.coordinator.createLocalDocument(title: "Child", parentID: serverID, ownerUserID: user)
        env.coordinator.recordPendingDelete(documentID: serverID, ownerUserID: user)
        let createdBody = Data(
            """
            {"id": "\(otherServerID.uuidString.lowercased())", "title": "Child",
             "abilities": {}, "content": "", "created_at": "2026-03-01T12:00:00Z",
             "updated_at": "2026-03-01T12:00:00Z", "depth": 1, "numchild": 0, "path": "00000A",
             "link_reach": "restricted", "link_role": "reader", "user_role": "owner"}
            """.utf8)
        let userBody = Data(#"{"id": "11111111-1111-4111-8111-111111111111", "email": "a@example.org"}"#.utf8)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            switch request.httpMethod {
            case "GET" where url.hasSuffix("users/me/"):
                return .init(statusCode: 200, headers: [:], body: userBody, error: nil)
            case "POST":
                return .init(statusCode: 201, headers: [:], body: createdBody, error: nil)
            case "DELETE":
                // Kept unsent, so the parent stays tombstoned through the precondition. A
                // DELETE that landed would discharge the tombstone in the same pass and
                // release the child for the wrong reason.
                return .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
            default:
                return .init(statusCode: 200, headers: [:], body: createdBody, error: nil)
            }
        }
        await env.coordinator.syncPendingDrafts()
        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "/children/"), 0, "precondition: held")

        env.coordinator.cancelPendingDelete(documentID: serverID)
        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(log.count(ofMethod: "POST", urlContaining: "/children/"), 1, "sent once the parent lives")
    }
}
