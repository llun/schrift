import XCTest

@testable import Schrift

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
        let (coordinator, draftStore, _) = makeCoordinator(draftServer: thisServer)

        coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "# Mine")

        XCTAssertEqual(draftStore.allDraftsOfEveryAccount().map(\.serverOrigin), [thisServer])
    }

    /// The same account and page id on two servers: only this server's draft is sent, and the
    /// other server's is neither shown, nor waiting, nor touched.
    func testOnlyThisServersDraftIsReplayedAndTheOtherServersIsKept() async throws {
        let log = RequestRecorder()
        stubSavePipeline(log: log)
        let (coordinator, draftStore, _) = makeCoordinator(draftServer: thisServer)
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

    /// Another account's draft on another server locks nobody out here either.
    func testAnotherAccountsDraftOnAnotherServerDoesNotMakeThePageReadOnly() throws {
        let (coordinator, _, _) = makeCoordinator(draftServer: thisServer)
        try otherServerStore().save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Theirs", updatedAt: Date(),
                ownerUserID: UUID()))

        XCTAssertFalse(coordinator.hasClassicDraftOfAnotherAccount(documentID: documentID))
    }

    /// A conflict recorded against another server's draft is not this server's document's.
    func testAnotherServersConflictShowsNoPillHere() throws {
        let (_, draftStore, _) = makeCoordinator(draftServer: thisServer)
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
        let (coordinator, draftStore, _) = makeCoordinator(draftServer: thisServer)
        let (mine, myScope) = nativeDraft(
            server: thisServer, owner: signedInUserID, updatedAt: Date(timeIntervalSince1970: 1_000))
        draftStore.save(mine)
        try otherServerStore().save(
            nativeDraft(server: otherServer, owner: UUID(), updatedAt: Date(timeIntervalSince1970: 2_000)).0)

        XCTAssertEqual(coordinator.nativeOwnership(documentID: documentID), .owned(myScope))
    }

    /// With no replica of its own here, another server's still keeps the page read-only.
    func testAnotherServersReplicaAloneStillKeepsThePageReadOnly() throws {
        let (coordinator, _, _) = makeCoordinator(draftServer: thisServer)
        try otherServerStore().save(
            nativeDraft(server: otherServer, owner: signedInUserID, updatedAt: Date()).0)

        XCTAssertEqual(coordinator.nativeOwnership(documentID: documentID), .unreadable)
    }

    private func relaunch(_ draftStore: PendingDraftStore) throws -> DocumentSaveCoordinator {
        let suite = try XCTUnwrap(draftSuiteNames.last)
        return DocumentSaveCoordinator(
            client: DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] }),
            draftStore: draftStore,
            replicaStore: ReplicaStore(
                directory: cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
                ownershipStore: ReplicaOwnershipStore(userDefaults: try XCTUnwrap(UserDefaults(suiteName: suite)))),
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            backgroundTasks: .noop, sleep: neverSleep)
    }
}
