import XCTest

@testable import Schrift
@testable import SchriftCore

/// A draft is shown, replayed and held only on the server it was written for, while another
/// server's draft stays on the device untouched.
@MainActor
final class DocumentSaveCoordinatorServerTests: DocumentSaveCoordinatorTestCase {
    private let thisServer = "https://docs.example.org"
    private let otherServer = "https://other.example.org"

    private func otherServerStore() throws -> PendingDraftStore {
        let suite = try XCTUnwrap(draftSuiteNames.last)
        return PendingDraftStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)), serverOrigin: otherServer)
    }

    func testADraftSavedThroughTheCoordinatorRecordsItsServer() {
        let (coordinator, draftStore, _) = makeCoordinator()

        coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "# Mine")

        XCTAssertEqual(draftStore.allDraftsOfEveryAccount().map(\.serverOrigin), [thisServer])
    }

    /// The same account and page id on two servers: only this server's draft is sent, and the
    /// other server's is neither shown, nor waiting, nor touched.
    func testOnlyThisServersDraftIsReplayedAndTheOtherServersIsKept() async throws {
        let log = RequestRecorder()
        stubSavePipeline(log: log)
        let (coordinator, draftStore, _) = makeCoordinator()
        try otherServerStore().save(
            PendingDraft(documentID: documentID, title: "Doc", markdown: "# Other server's", updatedAt: Date()))
        XCTAssertNil(coordinator.storedDraft(documentID: documentID), "another server's draft is not shown here")
        XCTAssertFalse(
            coordinator.hasClassicDraftOfAnyAccount(documentID: documentID), "nor waiting to sync: the page types")

        await coordinator.syncPendingDrafts()
        XCTAssertEqual(log.methods, [], "nothing of another server's is fetched or sent")

        draftStore.save(PendingDraft(documentID: documentID, title: "Doc", markdown: "# Mine", updatedAt: Date()))
        await coordinator.syncPendingDrafts()
        await waitUntil { draftStore.draft(for: self.documentID) == nil }

        XCTAssertEqual(savesInFlight(log), 1, "this server's draft is sent once")
        XCTAssertEqual(
            draftStore.allDraftsOfEveryAccount().map(\.markdown), ["# Other server's"],
            "the other server's draft stays on the device")
        XCTAssertEqual(try otherServerStore().draft(for: documentID)?.markdown, "# Other server's")
    }

    /// An editor reads cached bodies for its own client's server, so a body cached for the same
    /// account and page id on another server is never shown read-only here.
    func testAnEditorReadsCachedBodiesForItsClientsServerOnly() throws {
        let (coordinator, _, _) = makeCoordinator()
        let client = DocsAPIClient(
            baseURL: try XCTUnwrap(URL(string: "\(otherServer)/api/v1.0/")), session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })

        let viewModel = EditorViewModel(
            client: client, documentID: documentID, title: "Doc", saveCoordinator: coordinator)

        XCTAssertEqual(viewModel.contentCache.serverOrigin, otherServer)
    }

    /// Another account's draft on another server locks nobody out here either.
    func testAnotherAccountsDraftOnAnotherServerDoesNotMakeThePageReadOnly() throws {
        let (coordinator, _, _) = makeCoordinator()
        try otherServerStore().save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Theirs", updatedAt: Date(),
                ownerUserID: UUID()))

        XCTAssertFalse(coordinator.hasClassicDraftOfAnotherAccount(documentID: documentID))
    }

    /// A conflict recorded against another server's draft is not this server's document's.
    func testAnotherServersConflictShowsNoPillHere() throws {
        let (_, draftStore, _) = makeCoordinator()
        try otherServerStore().save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Other server's", updatedAt: Date(),
                conflictServerUpdatedAt: Date(timeIntervalSince1970: 1_800_000_000)))
        draftStore.save(
            PendingDraft(
                documentID: otherDocumentID, title: "Doc", markdown: "# Mine", updatedAt: Date(),
                conflictServerUpdatedAt: Date(timeIntervalSince1970: 1_800_000_000)))

        let relaunched = try relaunch(draftStore)

        XCTAssertNil(relaunched.conflict(for: documentID))
        XCTAssertNotNil(relaunched.conflict(for: otherDocumentID), "this server's hold still rehydrates")
        XCTAssertNotNil(try otherServerStore().draft(for: documentID)?.conflictServerUpdatedAt, "and the stamp is kept")
    }

    private func unboundStore() throws -> PendingDraftStore {
        PendingDraftStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: try XCTUnwrap(draftSuiteNames.last))))
    }

    /// Another account's draft still waiting for a server may be this server's: its account's next
    /// sign-in files it here. Typing over it meanwhile would let a native replica claim the page
    /// and leave that draft unsyncable once filed.
    func testAnotherAccountsDraftWaitingForAServerKeepsThePageReadOnly() throws {
        let (coordinator, _, _) = makeCoordinator()
        try unboundStore().save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Theirs", updatedAt: Date(), ownerUserID: UUID()))

        XCTAssertTrue(coordinator.hasClassicDraftOfAnotherAccount(documentID: documentID))
        XCTAssertTrue(coordinator.hasClassicDraftOfAnyAccount(documentID: documentID))
    }

    /// A waiting draft's conflict is held from the start: when its account's sign-in files it here
    /// with no new coordinator, its next edit is parked and the stored stamp survives.
    func testAWaitingDraftsConflictHoldsOnceItsAccountsSignInFilesIt() async throws {
        let log = RequestRecorder()
        stubSavePipeline(log: log)
        let (_, draftStore, _) = makeCoordinator()
        let theirs = UUID()
        try unboundStore().save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Theirs", updatedAt: Date(),
                conflictServerUpdatedAt: Date(timeIntervalSince1970: 1_800_000_000), ownerUserID: theirs))
        let coordinator = try relaunch(draftStore)

        draftStore.assignServerToDraftsOf(theirs)
        SignedInUserStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: try XCTUnwrap(draftSuiteNames.last))))
            .remember(theirs)
        coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "# Theirs, edited")

        XCTAssertNotNil(coordinator.conflict(for: documentID), "the hold is in force")
        XCTAssertEqual(draftStore.draft(for: documentID)?.markdown, "# Theirs, edited")
        XCTAssertNotNil(draftStore.draft(for: documentID)?.conflictServerUpdatedAt, "the stamp survives the edit")
        await waitAndConfirmNever { self.savesInFlight(log) > 0 }
    }

    /// The signed-in account's own draft still waiting for a server, once this server names the
    /// account outside a sign-in, is its page's draft here: shown, and a resolved conflict stays
    /// cleared on disk rather than coming back at every launch.
    func testFilingTheSignedInAccountsWaitingDraftLetsItsResolvedConflictStayCleared() throws {
        stubSavePipeline(log: RequestRecorder())
        let (_, draftStore, _) = makeCoordinator()
        try unboundStore().save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Mine", updatedAt: Date(),
                conflictServerUpdatedAt: Date(timeIntervalSince1970: 1_800_000_000), ownerUserID: signedInUserID))
        let coordinator = try relaunch(draftStore)
        XCTAssertNotNil(coordinator.conflict(for: documentID), "held while waiting")

        coordinator.fileWaitingDrafts(of: signedInUserID)
        XCTAssertEqual(coordinator.storedDraft(documentID: documentID)?.markdown, "# Mine", "its page shows it")
        coordinator.clearResolvedConflict(documentID: documentID)

        XCTAssertNil(try relaunch(draftStore).conflict(for: documentID), "the cleared hold does not come back")
        XCTAssertEqual(draftStore.draft(for: documentID)?.markdown, "# Mine", "and the draft is kept")
    }

    /// A stamp on disk the holds do not know of is never dropped by a keystroke.
    func testAnEditKeepsAStoredConflictStampTheHoldsDoNotKnow() {
        stubSavePipeline(log: RequestRecorder())
        let (coordinator, draftStore, _) = makeCoordinator()
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        draftStore.save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Mine", updatedAt: Date(),
                conflictServerUpdatedAt: stamp))

        coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "# Mine, edited")

        XCTAssertEqual(draftStore.draft(for: documentID)?.conflictServerUpdatedAt, stamp)
    }

    /// The production coordinator builds its own draft store: bound to its client's server, in
    /// the defaults its other stores read.
    func testACoordinatorBuiltWithoutADraftStoreSavesForItsClientsServer() throws {
        let suite = "DocumentSaveCoordinatorTests.\(UUID().uuidString)"
        draftSuiteNames.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        SignedInUserStore(userDefaults: defaults).remember(signedInUserID)
        let coordinator = DocumentSaveCoordinator(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            replicaStore: ReplicaStore(
                directory: cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults, directory: cacheDirectory.appendingPathComponent("Attachments")),
            attachmentCache: AttachmentCacheStore(directory: cacheDirectory.appendingPathComponent("AttachmentCache")),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)

        coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "# Mine")

        XCTAssertEqual(
            PendingDraftStore(userDefaults: defaults).allDraftsOfEveryAccount().map(\.serverOrigin), [thisServer])
    }

    private func nativeDraft(server: String, owner: UUID, updatedAt: Date) -> (PendingDraft, ReplicaScope) {
        let scope = ReplicaScope(serverOrigin: server, ownerUserID: owner, org: "docs", documentID: documentID)
        let manifest = ReplicaManifest(
            formatVersion: 1, scope: scope, generation: UUID(), revision: 0, checkpointSequence: 0,
            checkpoint: ReplicaFile(
                name: "\(UUID().uuidString).bin", byteCount: 2, digest: replicaDigest(Data([0, 0]))),
            journal: [], outbox: [], httpAcknowledgedThrough: 0, projectionCacheVersion: 1)
        let draft = PendingDraft(
            documentID: documentID, title: "Doc", markdown: "# Native", updatedAt: updatedAt,
            replica: ReplicaDraftReference(manifest: manifest, markdown: "# Native"))
        return (draft, scope)
    }

    /// The same page id native on two servers: this server's replica decides who owns it here,
    /// even when another server's draft is newer.
    func testThisServersReplicaOwnsThePageOverANewerOneOnAnotherServer() throws {
        let (coordinator, draftStore, _) = makeCoordinator()
        let (mine, myScope) = nativeDraft(
            server: thisServer, owner: signedInUserID, updatedAt: Date(timeIntervalSince1970: 1_000))
        draftStore.save(mine)
        try otherServerStore().save(
            nativeDraft(server: otherServer, owner: UUID(), updatedAt: Date(timeIntervalSince1970: 2_000)).0)

        XCTAssertEqual(coordinator.nativeOwnership(documentID: documentID), .owned(myScope))
    }

    /// With no replica of its own here, another server's still keeps the page read-only.
    func testAnotherServersReplicaAloneStillKeepsThePageReadOnly() throws {
        let (coordinator, _, _) = makeCoordinator()
        try otherServerStore().save(
            nativeDraft(server: otherServer, owner: signedInUserID, updatedAt: Date()).0)

        XCTAssertEqual(coordinator.nativeOwnership(documentID: documentID), .unreadable)
    }

    private func relaunch(_ draftStore: PendingDraftStore) throws -> DocumentSaveCoordinator {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: try XCTUnwrap(draftSuiteNames.last)))
        return DocumentSaveCoordinator(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            draftStore: draftStore,
            replicaStore: ReplicaStore(
                directory: cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults, directory: cacheDirectory.appendingPathComponent("Attachments")),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            backgroundTasks: .noop, sleep: neverSleep)
    }

    /// A cached body the launch left loose beside this account's draft, waiting for a server
    /// (as an earlier build left both); returns the suite's defaults.
    private func leaveLooseBodyBesideAWaitingDraft() throws -> UserDefaults {
        let defaults = try XCTUnwrap(UserDefaults(suiteName: try XCTUnwrap(draftSuiteNames.last)))
        PendingDraftStore(userDefaults: defaults).save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Waiting", updatedAt: Date(),
                ownerUserID: signedInUserID))
        DocumentContentCacheStore(
            directory: cacheDirectory.appendingPathComponent(signedInUserID.uuidString.lowercased())
        ).save(CachedDocumentContent(documentID: documentID, title: "Doc", markdown: "# Earlier", syncedAt: Date()))
        return defaults
    }

    /// `/users/me/` naming the account files its waiting drafts here, and the bodies they name.
    func testFilingWaitingDraftsFilesTheirLooseCachedBodies() throws {
        let (coordinator, draftStore, contentCache) = makeCoordinator(accountScopedCache: true)
        _ = try leaveLooseBodyBesideAWaitingDraft()
        XCTAssertNil(contentCache.content(for: documentID))

        coordinator.fileWaitingDrafts(of: signedInUserID)

        XCTAssertEqual(draftStore.draft(for: documentID)?.markdown, "# Waiting")
        XCTAssertEqual(contentCache.content(for: documentID)?.markdown, "# Earlier")
    }

    /// A repair that recovers the account's waiting drafts files them here, and their bodies.
    func testRecoveringQuarantinedDraftsFilesTheirLooseCachedBodies() throws {
        let (coordinator, draftStore, contentCache) = makeCoordinator(accountScopedCache: true)
        let defaults = try leaveLooseBodyBesideAWaitingDraft()
        let live = try XCTUnwrap(defaults.data(forKey: "dev.llun.Schrift.pendingDrafts"))
        defaults.set(live, forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        defaults.removeObject(forKey: "dev.llun.Schrift.pendingDrafts")

        XCTAssertTrue(coordinator.recoverQuarantinedDrafts())

        XCTAssertEqual(draftStore.draft(for: documentID)?.markdown, "# Waiting")
        XCTAssertEqual(contentCache.content(for: documentID)?.markdown, "# Earlier")
    }

    /// Production builds the coordinator's body and subpage caches itself, bound to its client's
    /// server.
    func testTheDefaultBodyAndSubpageCachesAreBoundToTheClientsServer() throws {
        let suiteName = "DocumentSaveCoordinatorTests.\(UUID().uuidString)"
        draftSuiteNames.append(suiteName)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let client = DocsAPIClient(
            baseURL: try XCTUnwrap(URL(string: "\(otherServer)/api/v1.0/")), session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })

        let coordinator = DocumentSaveCoordinator(
            client: client,
            replicaStore: ReplicaStore(
                directory: cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults, directory: cacheDirectory.appendingPathComponent("Attachments")),
            listCache: DocumentCacheStore(userDefaults: defaults, serverOrigin: otherServer),
            backgroundTasks: .noop, sleep: neverSleep)

        XCTAssertEqual(coordinator.contentCache.serverOrigin, otherServer)
        XCTAssertEqual(coordinator.childrenCache.serverOrigin, otherServer)
    }
}
