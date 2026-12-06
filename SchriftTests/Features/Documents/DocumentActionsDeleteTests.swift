import XCTest

@testable import Schrift
@testable import SchriftCore

/// The delete ladder, tested at the layer that owns it.
///
/// `OptionsViewModelTests` still covers the same branches through the sheet and is what
/// proves the extraction preserved behaviour — it passes unedited. These add the part that
/// is genuinely new: an immediate delete now purges the device and announces, which the
/// editor used to do for the one screen it was on and which no list surface could do at all.
@MainActor
final class DocumentActionsDeleteTests: DocumentActionsTestCase {
    /// A recorder that stands in for a list screen: the coordinator holds observers weakly, so
    /// this must be kept alive for the duration of the test.
    private final class DeletionRecorder {
        var seen: [UUID] = []
    }

    func testASuccessfulDeleteReportsDeleted() async {
        stubNoContent()
        let env = makeEnvironment()
        let outcome = await env.actions.delete(documentID: documentID)
        XCTAssertEqual(outcome, .deleted)
    }

    /// **The addition.** Before this, an immediate delete purged nothing — the editor's
    /// `handleDidDelete` did it, and only for the screen it was on. A swipe on a list has no
    /// editor, so without this the deleted document's body stayed cached and every other
    /// surface kept its row until a revalidation that offline never brings.
    func testASuccessfulDeletePurgesTheCachedBodyAndAnnounces() async {
        stubNoContent()
        let env = makeEnvironment()
        env.contentCache.save(
            CachedDocumentContent(
                documentID: documentID, title: "Q3 Planning", markdown: "# Body", syncedAt: Date()))
        XCTAssertNotNil(env.contentCache.content(for: documentID), "precondition")

        let recorder = DeletionRecorder()
        env.coordinator.observeDocumentDeleted(recorder) { recorder.seen.append($0) }

        _ = await env.actions.delete(documentID: documentID)

        XCTAssertNil(env.contentCache.content(for: documentID))
        XCTAssertEqual(recorder.seen, [documentID], "every list surface learns through this")
    }

    /// A 404 is what a co-author's delete looks like. Reporting it would ask the user to
    /// retry something with no work left in it.
    func testAnAlreadyDeletedDocumentReadsAsDeleted() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 404, headers: ["Content-Type": "application/json"], body: Data("{}".utf8), error: nil)
        }
        let env = makeEnvironment()
        let outcome = await env.actions.delete(documentID: documentID)
        XCTAssertEqual(outcome, .deleted)
        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: documentID))
    }

    func testARejectionOnTheMeritsFails() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }
        let env = makeEnvironment()
        let outcome = await env.actions.delete(documentID: documentID)
        XCTAssertEqual(outcome, .failed)
        XCTAssertFalse(env.coordinator.isPendingDelete(documentID: documentID), "nothing was queued")
    }

    func testARetryableFailureQueuesTheDeletionUnderTheSameID() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        let env = makeEnvironment()
        let outcome = await env.actions.delete(documentID: documentID)
        XCTAssertEqual(outcome, .queued(serverID: documentID))
        XCTAssertEqual(
            env.deletes.pendingDelete(
                for: documentID, serverOrigin: "https://docs.example.org", ownerUserID: ownerID)?
                .ownerUserID, ownerID)
    }

    func testEveryRetryableStatusQueues() async {
        for status in [500, 503, 429] {
            MockURLProtocol.reset()
            MockURLProtocol.stubHandler = { _ in .init(statusCode: status, headers: [:], body: Data(), error: nil) }
            let env = makeEnvironment()
            let outcome = await env.actions.delete(documentID: documentID)
            XCTAssertEqual(outcome, .queued(serverID: documentID), "status \(status) should queue")
        }
    }

    /// A deletion nobody can be attributed to would be neither sent nor shown — it would
    /// vanish, leaving a row that looks alive.
    func testQueueingRequiresAKnownAccount() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let suiteName = "DocumentActionsTests.anon.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        let deletes = PendingDocumentDeleteStore(userDefaults: defaults)
        let replicaDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DocumentActionsTests/\\(UUID().uuidString)", isDirectory: true)
        cacheDirectories.append(replicaDirectory)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: ReplicaStore(
                directory: replicaDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            createStore: PendingDocumentCreateStore(userDefaults: defaults), deleteStore: deletes,
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        // No `remember` — the account is unknown.
        let actions = DocumentActions(
            client: client, saveCoordinator: coordinator,
            signedInUser: SignedInUserStore(userDefaults: defaults))

        let outcome = await actions.delete(documentID: documentID)
        XCTAssertEqual(outcome, .failed)
        XCTAssertNil(
            deletes.pendingDelete(
                for: documentID, serverOrigin: "https://docs.example.org", ownerUserID: ownerID))
    }

    func testAnUncheckpointedLocalDocumentIsDeletedWithNoRequest() async {
        let log = RequestRecorder()
        stubNoContent(log)
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)

        let outcome = await env.actions.delete(documentID: document.id)
        XCTAssertEqual(outcome, .deleted)
        XCTAssertEqual(log.count(ofMethod: "DELETE"), 0, "there is nothing on the server to delete")
        XCTAssertNil(env.creates.create(for: document.id))
        XCTAssertNil(env.drafts.draft(for: document.id))
    }

    func testACheckpointedRecordDeletesItsServerCopyToo() async {
        let log = RequestRecorder()
        stubNoContent(log)
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        var record = env.creates.create(for: document.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        // Rebuilt so the mirror picks the checkpoint up, exactly as a relaunch would.
        let coordinator = DocumentSaveCoordinator(
            client: env.client, draftStore: env.drafts, replicaStore: env.replicaStore,
            contentCache: env.contentCache,
            createStore: env.creates, deleteStore: env.deletes,
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let actions = DocumentActions(
            client: env.client, saveCoordinator: coordinator, signedInUser: env.signedIn)

        let outcome = await actions.delete(documentID: document.id)
        XCTAssertEqual(outcome, .deleted)
        XCTAssertEqual(
            log.count(ofMethod: "DELETE", urlContaining: serverID.uuidString.lowercased()), 1)
        XCTAssertNil(env.creates.create(for: document.id), "or a replay would re-POST it")
    }

    /// A checkpointed record that is not this session's (another account here) names a server
    /// copy this session must not DELETE; dropping the record instead would discard that
    /// account's unsent work while reporting a deletion that never happened.
    func testAnotherAccountsCheckpointedRecordIsNeitherDeletedNorReportedDeleted() async throws {
        let log = RequestRecorder()
        stubNoContent(log)
        let env = makeEnvironment(signedInUserID: UUID())
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        var record = try XCTUnwrap(env.creates.create(for: document.id))
        record.syncedServerID = serverID
        env.creates.save(record)
        let coordinator = DocumentSaveCoordinator(
            client: env.client, draftStore: env.drafts, replicaStore: env.replicaStore,
            contentCache: env.contentCache,
            createStore: env.creates, deleteStore: env.deletes,
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let actions = DocumentActions(
            client: env.client, saveCoordinator: coordinator, signedInUser: env.signedIn)

        let outcome = await actions.delete(documentID: document.id)

        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(log.count(ofMethod: "DELETE"), 0)
        XCTAssertNotNil(env.creates.create(for: document.id), "the owner's unsent work must survive")
    }

    /// **The resurrection guard.**
    ///
    /// A checkpointed record's document is met from a *list* under its **server** id, where
    /// `isPendingCreate` answers false — so the pending-create branch never runs and, before
    /// `completeImmediateDelete`, nothing cleared the create record or its draft. The next
    /// resume would GET that id, take the expected 404, clear the checkpoint, and the pass
    /// after that would re-POST the document the user had just deleted, body and all.
    ///
    /// This is the one case the naive port of the ladder would have shipped broken, and it is
    /// unreachable from the Options sheet, which always addresses the *local* id.
    func testDeletingACheckpointedDocumentByItsServerIDClearsTheRecordThatWouldRePostIt() async {
        stubNoContent()
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        var record = env.creates.create(for: document.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        let coordinator = DocumentSaveCoordinator(
            client: env.client, draftStore: env.drafts, replicaStore: env.replicaStore,
            contentCache: env.contentCache,
            createStore: env.creates, deleteStore: env.deletes,
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let actions = DocumentActions(
            client: env.client, saveCoordinator: coordinator, signedInUser: env.signedIn)

        // Deleted the way a list row addresses it — by the server id, not the local one.
        let outcome = await actions.delete(documentID: serverID)
        XCTAssertEqual(outcome, .deleted)

        XCTAssertNil(
            env.creates.create(for: document.id),
            "the create record survived and would re-POST the deleted document")
        XCTAssertNil(env.drafts.draft(for: document.id), "…and its body with it")
    }

    /// Nothing local is cleared on the queued path: the record, its draft and its subtree are
    /// exactly what the undo restores.
    func testAQueuedDeletionOfACheckpointedRecordKeepsTheRecordAndDraft() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        var record = env.creates.create(for: document.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        let coordinator = DocumentSaveCoordinator(
            client: env.client, draftStore: env.drafts, replicaStore: env.replicaStore,
            contentCache: env.contentCache,
            createStore: env.creates, deleteStore: env.deletes,
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let actions = DocumentActions(
            client: env.client, saveCoordinator: coordinator, signedInUser: env.signedIn)

        let outcome = await actions.delete(documentID: document.id)
        XCTAssertEqual(outcome, .queued(serverID: serverID))
        XCTAssertNotNil(env.creates.create(for: document.id))
        XCTAssertNotNil(env.drafts.draft(for: document.id))
        XCTAssertEqual(
            env.deletes.pendingDelete(
                for: serverID, serverOrigin: "https://docs.example.org", ownerUserID: ownerID)?
                .ownerUserID, ownerID)
    }

    func testALocallyCreatedDocumentIsReportedAsLocal() {
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        XCTAssertTrue(env.actions.isLocalDocument(document.id))
        XCTAssertFalse(env.actions.isLocalDocument(documentID))
    }

    /// **The premise `EditorView` now depends on.** Its `onDeleted` no longer tears the
    /// session down for a made deletion, because `completeImmediateDelete` announces and the
    /// screen's own `noteDocumentDeleted` does it. That premise has to hold on the
    /// pending-create branch too — and it did not: deleting a locally-created document from
    /// its own editor left `isDocumentDiscarded` false with the autosave still running, and a
    /// dirty screen's flush on disappear would then write a fresh draft under the id whose
    /// record had just been dropped.
    func testAnUncheckpointedLocalDeleteAnnouncesToo() async {
        stubNoContent()
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        let recorder = DeletionRecorder()
        env.coordinator.observeDocumentDeleted(recorder) { recorder.seen.append($0) }

        _ = await env.actions.delete(documentID: document.id)

        XCTAssertEqual(recorder.seen, [document.id])
    }

    /// A checkpointed record is known under **both** ids — the local one every trace is keyed
    /// on, and the server one the lists show and any other editor was reached by — so both owe
    /// the purge and the announcement.
    func testACheckpointedLocalDeleteAnnouncesBothItsIDs() async {
        stubNoContent()
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        var record = env.creates.create(for: document.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        let coordinator = DocumentSaveCoordinator(
            client: env.client, draftStore: env.drafts, replicaStore: env.replicaStore,
            contentCache: env.contentCache,
            createStore: env.creates, deleteStore: env.deletes,
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let actions = DocumentActions(
            client: env.client, saveCoordinator: coordinator, signedInUser: env.signedIn)
        let recorder = DeletionRecorder()
        coordinator.observeDocumentDeleted(recorder) { recorder.seen.append($0) }

        _ = await actions.delete(documentID: document.id)

        XCTAssertEqual(Set(recorder.seen), [document.id, serverID])
    }

    /// The server id is read **before** the purge drops the record — afterwards
    /// `syncedServerID` answers nil and the server id's rows and caches would be stranded.
    func testACheckpointedLocalDeletePurgesTheServerIDsCachedBody() async {
        stubNoContent()
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        var record = env.creates.create(for: document.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        env.contentCache.save(
            CachedDocumentContent(
                documentID: serverID, title: "Q3", markdown: "# Body", syncedAt: Date()))
        let coordinator = DocumentSaveCoordinator(
            client: env.client, draftStore: env.drafts, replicaStore: env.replicaStore,
            contentCache: env.contentCache,
            createStore: env.creates, deleteStore: env.deletes,
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let actions = DocumentActions(
            client: env.client, saveCoordinator: coordinator, signedInUser: env.signedIn)

        _ = await actions.delete(documentID: document.id)

        XCTAssertNil(env.contentCache.content(for: serverID))
    }

    /// The checkpointed branch's own 404 — the one whose comment explains it prevents the
    /// re-POST resurrection, and the branch the ladder had drifted on before. Only the plain
    /// branch's 404 was covered.
    func testA404OnTheCheckpointedCopyStillClearsTheRecord() async {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 404, headers: ["Content-Type": "application/json"], body: Data("{}".utf8), error: nil)
        }
        let env = makeEnvironment()
        let document = env.coordinator.createLocalDocument(
            title: "Untitled document", parentID: nil, ownerUserID: ownerID)
        var record = env.creates.create(for: document.id)!
        record.syncedServerID = serverID
        env.creates.save(record)
        let coordinator = DocumentSaveCoordinator(
            client: env.client, draftStore: env.drafts, replicaStore: env.replicaStore,
            contentCache: env.contentCache,
            createStore: env.creates, deleteStore: env.deletes,
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            serverOrigin: "https://docs.example.org", backgroundTasks: .noop, sleep: neverSleep)
        let actions = DocumentActions(
            client: env.client, saveCoordinator: coordinator, signedInUser: env.signedIn)

        let outcome = await actions.delete(documentID: document.id)

        XCTAssertEqual(outcome, .deleted)
        XCTAssertNil(env.creates.create(for: document.id), "or the next resume re-POSTs it")
        XCTAssertNil(env.drafts.draft(for: document.id))
    }
}
