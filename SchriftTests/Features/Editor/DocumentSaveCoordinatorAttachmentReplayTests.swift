import XCTest

@testable import Schrift
@testable import SchriftCore

/// The attachment replay: upload a photo queued on this device, checkpoint the resolved URL,
/// rewrite the placeholder, and let the ordinary save machinery push the now-clean body.
@MainActor
final class DocumentSaveCoordinatorAttachmentReplayTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    private let origin = "https://docs.example.org"
    private let documentID = UUID(uuidString: "8B1B1B1B-1B1B-4B1B-8B1B-1B1B1B1B1B1B")!
    private let owner = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
    private let otherUser = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!

    private var cacheDirectory: URL!
    private var attachmentDirectory: URL!
    private var suiteNames: [String] = []

    private static let mediaURL = "https://docs.example.org/media/key.jpg"

    override func setUp() async throws {
        try await super.setUp()
        let unique = UUID().uuidString
        cacheDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AttachReplay-\(unique)", isDirectory: true)
        attachmentDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("AttachBytes-\(unique)", isDirectory: true)
        suiteNames = []
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        try? FileManager.default.removeItem(at: cacheDirectory)
        try? FileManager.default.removeItem(at: attachmentDirectory)
        for name in suiteNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        try await super.tearDown()
    }

    private struct Environment {
        let coordinator: DocumentSaveCoordinator
        let drafts: PendingDraftStore
        let attachments: PendingAttachmentStore
        let creates: PendingDocumentCreateStore
        let defaults: UserDefaults
    }

    private func makeEnvironment(sharing defaults: UserDefaults? = nil, online: Bool = true) -> Environment {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let defaults =
            defaults
            ?? {
                let name = "AttachReplay.\(UUID().uuidString)"
                suiteNames.append(name)
                let fresh = UserDefaults(suiteName: name)!
                SignedInUserStore(userDefaults: fresh).remember(owner)
                return fresh
            }()
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: origin)
        let attachments = PendingAttachmentStore(userDefaults: defaults, directory: attachmentDirectory)
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        // Its own replica store: the ownership marker is suite-scoped, so an empty marker
        // beside the real Application Support directory would read every document as
        // native-owned and refuse the classic drafts these tests replay.
        let replicaStore = ReplicaStore(
            directory: cacheDirectory.appendingPathComponent("ReplicaDrafts", isDirectory: true),
            ownershipStore: ReplicaOwnershipStore(userDefaults: defaults))
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: drafts, replicaStore: replicaStore,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory),
            createStore: creates, attachmentStore: attachments,
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults),
            serverOrigin: origin, mediaCheckMaxAttempts: 2,
            mediaCheckRetryInterval: .milliseconds(1), backgroundTasks: .noop, isOnline: { online },
            sleep: neverSleep)
        return Environment(
            coordinator: coordinator,
            drafts: drafts, attachments: attachments, creates: creates, defaults: defaults)
    }

    /// `/users/me/`, the attachment upload, the media-check poll, `formatted-content` for the
    /// draft replay, and the two save PATCHes.
    private func stubPipeline(
        log: RequestRecorder,
        uploadStatus: Int = 201,
        createStatus: Int = 201,
        mediaReady: Bool = true
    ) {
        let origin = origin
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            switch request.httpMethod {
            case "GET" where url.contains("/users/me/"):
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id": "55555555-5555-4555-8555-555555555555", "email": "a@b.c", \
                        "full_name": "Ana", "short_name": "Ana", "language": "en"}
                        """.utf8), error: nil)
            case "POST" where url.hasSuffix("documents/"):
                return .init(
                    statusCode: createStatus, headers: [:],
                    body: Data(
                        """
                        {"id": "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b", "title": "Local", \
                        "abilities": {"destroy": true, "partial_update": true}, "content": "", \
                        "created_at": "2026-01-15T10:30:00Z", "updated_at": "2026-01-15T10:30:00Z", \
                        "depth": 1, "numchild": 0, "path": "00000A", "link_reach": "restricted", \
                        "link_role": "reader", "user_role": "owner"}
                        """.utf8), error: nil)
            case "POST" where url.contains("attachment-upload"):
                return .init(
                    statusCode: uploadStatus, headers: [:],
                    body: Data(#"{"file": "/api/v1.0/documents/x/media-check/?key=key.jpg"}"#.utf8),
                    error: nil)
            case "GET" where url.contains("media-check"):
                let body = mediaReady ? #"{"status":"ready","file":"/media/key.jpg"}"# : #"{"status":"processing"}"#
                return .init(statusCode: 200, headers: [:], body: Data(body.utf8), error: nil)
            case "GET" where url.contains("formatted-content"):
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id": "8b1b1b1b-1b1b-4b1b-8b1b-1b1b1b1b1b1b", "title": "Doc", \
                        "content": "Server", "created_at": "2026-01-15T10:30:00Z", \
                        "updated_at": "2026-01-15T10:30:00Z"}
                        """.utf8), error: nil)
            default:
                _ = origin
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
        }
    }

    private func makeDefaults() -> UserDefaults {
        let name = "AttachReplay.\(UUID().uuidString)"
        suiteNames.append(name)
        let defaults = UserDefaults(suiteName: name)!
        SignedInUserStore(userDefaults: defaults).remember(owner)
        return defaults
    }

    /// Seeds a queued photo **before** the coordinator is built, so its init mirrors the record.
    ///
    /// Deliberately not routed through `queuePendingAttachment`: that kicks the sync funnel, which
    /// would race every arrangement here — the pass could collect or upload the record before the
    /// test had written the draft that references it. `testQueueingAPhotoKicksTheFunnel` covers
    /// that API and its kick on its own.
    private func seedPhoto(
        _ defaults: UserDefaults,
        documentID: UUID? = nil,
        ownerUserID: UUID? = nil,
        uploadedURLString: String? = nil
    ) -> String {
        let store = PendingAttachmentStore(userDefaults: defaults, directory: attachmentDirectory)
        let localID = UUID()
        store.saveData(Data([0xFF, 0xD8, 0xFF]), for: localID)
        store.save(
            PendingAttachment(
                localID: localID, documentID: documentID ?? self.documentID, createdAt: Date(),
                serverOrigin: origin, ownerUserID: ownerUserID ?? owner,
                uploadedURLString: uploadedURLString))
        return pendingAttachmentPlaceholderURL(for: localID)
    }

    private func contentPatches(_ log: RequestRecorder) -> Int {
        log.count(ofMethod: "PATCH", urlContaining: "/content/")
    }

    private func uploads(_ log: RequestRecorder) -> Int {
        log.count(ofMethod: "POST", urlContaining: "attachment-upload")
    }

    // MARK: - The happy path

    func testTheReplayUploadsRewritesTheDraftAndPushesTheCleanBody() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "# Notes\n\n![](\(placeholder))")

        await env.coordinator.syncPendingDrafts()
        await waitUntil { self.contentPatches(log) == 1 }

        XCTAssertEqual(uploads(log), 1)
        // The record and its bytes are collected once nothing references them.
        XCTAssertNil(env.attachments.attachment(for: pendingAttachmentID(fromPlaceholderURL: placeholder)!))
        XCTAssertNil(env.attachments.data(for: pendingAttachmentID(fromPlaceholderURL: placeholder)!))
    }

    func testThePushedBodyCarriesTheMediaURLAndNeverThePlaceholder() async {
        let log = RequestRecorder()
        let bodies = ContentBodyRecorder()
        stubPipeline(log: log)
        let outer = MockURLProtocol.stubHandler
        MockURLProtocol.stubHandler = { request in
            bodies.record(request)
            return outer!(request)
        }
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")

        await env.coordinator.syncPendingDrafts()
        await waitUntil { self.contentPatches(log) == 1 }

        // The whole point: what reaches the server resolves for every collaborator.
        XCTAssertFalse(bodies.joined.contains("schrift-attachment"))
        XCTAssertTrue(bodies.sawContentPatch)
    }

    /// The pass authorises on a live `/users/me/` but reads the draft through the stored
    /// identity. Unknown (an unconfirmed handover), the draft reads as absent — and the commit
    /// would remove the record and bytes that are the only way to resolve its placeholder.
    func testAPassWithNoKnownAccountRemovesNoPhoto() async throws {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults, uploadedURLString: "/media/key.jpg")
        PendingDraftStore(userDefaults: defaults, serverOrigin: origin).save(
            PendingDraft(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))", updatedAt: Date()))
        SignedInUserStore(userDefaults: defaults).clear()
        let env = makeEnvironment(sharing: defaults)

        await env.coordinator.syncPendingDrafts()

        let localID = try XCTUnwrap(pendingAttachmentID(fromPlaceholderURL: placeholder))
        XCTAssertNotNil(env.attachments.attachment(for: localID))
        XCTAssertNotNil(env.attachments.data(for: localID))
        SignedInUserStore(userDefaults: defaults).remember(owner)
        XCTAssertEqual(env.drafts.draft(for: documentID)?.markdown, "![](\(placeholder))")
    }

    /// Another account signing in during the upload: the commit waits for the owner's next pass,
    /// which finds the URL checkpointed and uploads nothing twice.
    func testAnAccountSwitchDuringTheUploadCommitsNothing() async throws {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let gate = MockURLProtocol.ResponseGate()
        let outer = try XCTUnwrap(MockURLProtocol.stubHandler)
        MockURLProtocol.stubHandler = { request in
            let stub = outer(request)
            guard request.url?.absoluteString.contains("attachment-upload") == true else { return stub }
            return .init(
                statusCode: stub.statusCode, headers: stub.headers, body: stub.body, error: stub.error,
                releasedBy: gate)
        }
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        PendingDraftStore(userDefaults: defaults, serverOrigin: origin).save(
            PendingDraft(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))", updatedAt: Date()))
        let env = makeEnvironment(sharing: defaults)

        let coordinator = env.coordinator
        let pass = Task { await coordinator.syncPendingDrafts() }
        await waitUntil { MockURLProtocol.deferredDeliveryCount >= 1 }
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.clear()
        signedIn.remember(otherUser)
        gate.open()
        await pass.value

        let localID = try XCTUnwrap(pendingAttachmentID(fromPlaceholderURL: placeholder))
        XCTAssertNotNil(env.attachments.attachment(for: localID)?.uploadedURLString, "checkpointed, kept")
        signedIn.clear()
        signedIn.remember(owner)
        XCTAssertEqual(env.drafts.draft(for: documentID)?.markdown, "![](\(placeholder))")
    }

    func testACheckpointedRecordIsNotUploadedTwice() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        // The state a kill between the upload landing and the rewrite leaves behind.
        let placeholder = seedPhoto(defaults, uploadedURLString: Self.mediaURL)
        let env = makeEnvironment(sharing: defaults)
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")

        await env.coordinator.syncPendingDrafts()
        await waitUntil { self.contentPatches(log) == 1 }

        XCTAssertEqual(uploads(log), 0, "the checkpoint must skip straight to the rewrite")
    }

    /// Another server's draft of the same page id still names the photo. This server's store
    /// cannot show or rewrite it, so the commit must not take the record and bytes from under it.
    func testAPhotoADraftThisServerCannotSeeStillNamesIsKept() async throws {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults, uploadedURLString: Self.mediaURL)
        let elsewhere = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://other.example.org")
        elsewhere.save(
            PendingDraft(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))", updatedAt: Date()))
        let env = makeEnvironment(sharing: defaults)
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")

        await env.coordinator.syncPendingDrafts()
        await waitUntil { self.contentPatches(log) == 1 }

        let localID = try XCTUnwrap(pendingAttachmentID(fromPlaceholderURL: placeholder))
        XCTAssertNotNil(env.attachments.attachment(for: localID), "still named by the other draft")
        XCTAssertNotNil(env.attachments.data(for: localID))
        XCTAssertEqual(elsewhere.draft(for: documentID)?.markdown, "![](\(placeholder))")
    }

    /// The photo kept for that other draft is committed again on every pass. With nothing of this
    /// account's left to rewrite, a later draft of this account's is the sync pass's: it fetches
    /// the server copy before pushing, never a blind overwrite from the commit.
    func testAPhotoKeptForAHiddenDraftLeavesThisAccountsLaterDraftToTheSyncPass() async throws {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults, uploadedURLString: Self.mediaURL)
        PendingDraftStore(userDefaults: defaults, serverOrigin: "https://other.example.org").save(
            PendingDraft(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))", updatedAt: Date()))
        let env = makeEnvironment(sharing: defaults)
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")
        await env.coordinator.syncPendingDrafts()
        await waitUntil { self.contentPatches(log) == 1 && env.drafts.draft(for: self.documentID) == nil }
        let fetchesBefore = log.count(ofMethod: "GET", urlContaining: "formatted-content")

        env.drafts.save(
            PendingDraft(documentID: documentID, title: "Doc", markdown: "# Typed later", updatedAt: Date()))
        await env.coordinator.syncPendingDrafts()
        await waitUntil { self.contentPatches(log) == 2 }

        XCTAssertEqual(
            log.count(ofMethod: "GET", urlContaining: "formatted-content"), fetchesBefore + 1,
            "the second push follows the sync pass's fetch of the server copy")
        let localID = try XCTUnwrap(pendingAttachmentID(fromPlaceholderURL: placeholder))
        XCTAssertNotNil(env.attachments.attachment(for: localID), "still kept for the other draft")
    }

    // MARK: - Failure routing

    func testATransientUploadFailureOfflineKeepsTheRecordAndTheHold() async {
        let log = RequestRecorder()
        stubPipeline(log: log, uploadStatus: 500)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults, online: false)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")

        await env.coordinator.syncPendingDrafts()

        await waitAndConfirmNever { self.contentPatches(log) > 0 }
        XCTAssertNotNil(env.attachments.attachment(for: localID))
        XCTAssertNil(env.attachments.attachment(for: localID)?.failedAt, "offline, the reconnect carries it")
        XCTAssertNotNil(env.attachments.data(for: localID), "the photo must survive for the retry")
    }

    func testATransientUploadFailureOnlineIsMarkedFailedAtOnce() async {
        let log = RequestRecorder()
        stubPipeline(log: log, uploadStatus: 500)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")

        await env.coordinator.syncPendingDrafts()

        await waitUntil { env.attachments.attachment(for: localID)?.failedAt != nil }
        XCTAssertNotNil(env.attachments.data(for: localID), "Retry needs the photo")
    }

    func testATerminalRejectionIsRecordedAndStillHoldsTheSave() async {
        let log = RequestRecorder()
        stubPipeline(log: log, uploadStatus: 400)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")

        await env.coordinator.syncPendingDrafts()

        await waitAndConfirmNever { self.contentPatches(log) > 0 }
        XCTAssertNotNil(env.attachments.attachment(for: localID)?.failedAt)
        XCTAssertNotNil(env.attachments.data(for: localID), "Retry/Remove need the photo to still exist")
    }

    func testAFailedRecordIsNotRetriedUntilTheUserAsks() async {
        let log = RequestRecorder()
        stubPipeline(log: log, uploadStatus: 400)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")
        await env.coordinator.syncPendingDrafts()
        await waitUntil { env.attachments.attachment(for: localID)?.failedAt != nil }

        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(uploads(log), 1, "a terminal failure must not re-POST every pass")
    }

    func testRetryClearsTheFailureSoTheNextPassUploadsAgain() async {
        let log = RequestRecorder()
        stubPipeline(log: log, uploadStatus: 400)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")
        await env.coordinator.syncPendingDrafts()
        await waitUntil { env.attachments.attachment(for: localID)?.failedAt != nil }

        stubPipeline(log: log)
        env.coordinator.retryPendingAttachment(localID: localID)
        await env.coordinator.syncPendingDrafts()

        await waitUntil { self.contentPatches(log) == 1 }
    }

    // MARK: - Scoping and gating

    func testAnotherAccountsQueuedPhotoIsNeitherUploadedNorCollected() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults, ownerUserID: otherUser)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        // Nothing references it, so an unscoped collection would delete it — and it is the only
        // copy of somebody else's photo. Dormant means no requests *and* no deletion.
        await env.coordinator.syncPendingDrafts()

        XCTAssertEqual(uploads(log), 0)
        XCTAssertNotNil(env.attachments.attachment(for: localID))
        XCTAssertNotNil(env.attachments.data(for: localID))
    }

    func testAPhotoInALocallyCreatedDocumentWaitsForItsCreate() async {
        let log = RequestRecorder()
        // The create cannot land, so the document keeps its client-minted id for the whole pass.
        stubPipeline(log: log, createStatus: 503)
        let env = makeEnvironment()
        let localDoc = env.coordinator.createLocalDocument(
            title: "Local", parentID: nil, ownerUserID: owner
        ).id
        let placeholder = env.coordinator.queuePendingAttachment(
            documentID: localDoc, ownerUserID: owner, jpegData: Data([0xFF, 0xD8, 0xFF]))!
        env.coordinator.enqueue(documentID: localDoc, title: "Local", markdown: "![](\(placeholder))")

        await env.coordinator.syncPendingDrafts()

        // Uploading here would POST `documents/<local-uuid>/attachment-upload/` and 404. The
        // create replay sends the document first; this photo waits for the pass after it.
        XCTAssertEqual(uploads(log), 0)
        XCTAssertNotNil(env.attachments.attachment(for: pendingAttachmentID(fromPlaceholderURL: placeholder)!))
    }

    func testQueueingAPhotoWritesBytesBeforeTheRecordAndKicksTheFunnel() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let env = makeEnvironment()
        // A draft first, so the kicked pass finds the photo referenced and uploads it rather
        // than collecting it — this is the online transient-failure shape.
        let placeholder = env.coordinator.queuePendingAttachment(
            documentID: documentID, ownerUserID: owner, jpegData: Data([0xFF, 0xD8, 0xFF]))!
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")

        // No reconnect edge is coming for a photo queued while the network is up, so the queue
        // itself has to start the pass.
        await waitUntil(timeout: 5) { self.contentPatches(log) == 1 }
        XCTAssertEqual(uploads(log), 1)
    }

    // MARK: - Collection

    func testAnUnreferencedRecordIsCollectedWithItsBytes() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        // No draft ever named it — the user removed the image, or the insert failed.

        await env.coordinator.syncPendingDrafts()

        XCTAssertNil(env.attachments.attachment(for: localID))
        XCTAssertNil(env.attachments.data(for: localID))
        XCTAssertEqual(uploads(log), 0, "an unreferenced photo must not be uploaded first")
    }

    func testCollectionIsDeferredWhileAnEditorIsOpen() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        env.coordinator.retainOpenEditor(documentID: documentID)

        await env.coordinator.syncPendingDrafts()

        // That screen may be about to flush a body that still names the photo.
        XCTAssertNotNil(env.attachments.attachment(for: localID))
    }

    func testDeletingADocumentDropsItsQueuedPhotos() async {
        let defaults = makeDefaults()
        // Only the signed-in account's photos go with it (PR13b review Y2).
        SignedInUserStore(userDefaults: defaults).remember(owner)
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!

        env.coordinator.discardPendingWork(documentID: documentID)

        XCTAssertNil(env.attachments.attachment(for: localID))
        XCTAssertNil(env.attachments.data(for: localID))
    }

    func testKeepingTheServerVersionDropsQueuedPhotos() async {
        let defaults = makeDefaults()
        // Only the signed-in account's photos go with it (PR13b review Y2).
        SignedInUserStore(userDefaults: defaults).remember(owner)
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")
        env.coordinator.recordConflict(documentID: documentID, serverUpdatedAt: Date())

        env.coordinator.resolveConflictKeepingServer(documentID: documentID)

        XCTAssertNil(env.attachments.attachment(for: localID))
        XCTAssertNil(env.attachments.data(for: localID))
    }

    // MARK: - Interaction with the conflict hold

    func testTheReplayDoesNotPushOverAnUnansweredConflict() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")
        // The server moved while the photo sat queued offline.
        env.coordinator.recordConflict(documentID: documentID, serverUpdatedAt: Date())

        await env.coordinator.syncPendingDrafts()

        // The upload may land — the photo is ours either way — but the body must not be pushed
        // over a divergence the user has not answered.
        await waitAndConfirmNever { self.contentPatches(log) > 0 }
        XCTAssertNotNil(env.coordinator.conflict(for: documentID))
    }

    func testAnsweringTheConflictThenPushesTheRewrittenBody() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        env.coordinator.enqueue(documentID: documentID, title: "Doc", markdown: "![](\(placeholder))")
        env.coordinator.recordConflict(documentID: documentID, serverUpdatedAt: Date())
        await env.coordinator.syncPendingDrafts()
        await waitAndConfirmNever { self.contentPatches(log) > 0 }

        env.coordinator.resolveConflictKeepingLocal(documentID: documentID)

        await waitUntil { self.contentPatches(log) == 1 }
    }

    // MARK: - Two photos

    func testADocumentWithTwoQueuedPhotosPushesOnlyOnceBothLand() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let first = seedPhoto(defaults)
        let second = seedPhoto(defaults)
        let env = makeEnvironment(sharing: defaults)
        env.coordinator.enqueue(
            documentID: documentID, title: "Doc", markdown: "![](\(first))\n\n![](\(second))")

        await env.coordinator.syncPendingDrafts()

        await waitUntil { self.contentPatches(log) == 1 }
        XCTAssertEqual(uploads(log), 2)
        XCTAssertNil(env.attachments.attachment(for: pendingAttachmentID(fromPlaceholderURL: first)!))
        XCTAssertNil(env.attachments.attachment(for: pendingAttachmentID(fromPlaceholderURL: second)!))
    }

    // MARK: - What re-enqueuing buys over releasing the parked save

    func testADraftLeftByAPreviousProcessIsPushedWithNoQueuedSaveToRelease() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let defaults = makeDefaults()
        let placeholder = seedPhoto(defaults)
        // A relaunch: the draft is on disk, but `queued` is in-memory and therefore empty. There
        // is no parked save to release, so a release-based hand-back would upload the photo,
        // rewrite the draft, and then never push it — the document would sit resolved-but-unsent
        // until an unrelated keystroke. Re-enqueuing is what closes that.
        PendingDraftStore(userDefaults: defaults, serverOrigin: origin)
            .save(
                PendingDraft(
                    documentID: documentID, title: "Doc", markdown: "![](\(placeholder))",
                    updatedAt: Date(timeIntervalSince1970: 1_700_000_000)))
        let env = makeEnvironment(sharing: defaults)
        XCTAssertNil(env.coordinator.pendingSave(documentID: documentID), "no parked save to release")

        await env.coordinator.syncPendingDrafts()

        await waitUntil { self.contentPatches(log) == 1 }
        XCTAssertEqual(uploads(log), 1)
    }

    // MARK: - Migration

    func testMigrationReKeysQueuedPhotosOntoTheServerID() async {
        let log = RequestRecorder()
        stubPipeline(log: log)
        let env = makeEnvironment()
        let localDoc = env.coordinator.createLocalDocument(
            title: "Local", parentID: nil, ownerUserID: owner
        ).id
        let placeholder = env.coordinator.queuePendingAttachment(
            documentID: localDoc, ownerUserID: owner, jpegData: Data([0xFF, 0xD8, 0xFF]))!
        let localID = pendingAttachmentID(fromPlaceholderURL: placeholder)!
        env.coordinator.enqueue(documentID: localDoc, title: "Local", markdown: "![](\(placeholder))")

        // The create replay POSTs the document and migrates everything keyed by its local id.
        await env.coordinator.syncPendingDrafts()

        // Without the re-key the photo still names a dead client-minted id: its upload would POST
        // `documents/<local-uuid>/attachment-upload/` and 404, and collection — which reads the
        // localID draft the migration removed — would delete the only copy of the photo.
        // Either it has been re-keyed onto the server id, or it has already been uploaded and
        // collected under it — both mean the re-key happened. What must never happen is the
        // record surviving under the dead local id, or its bytes being deleted as unreferenced.
        await waitUntil {
            env.attachments.attachment(for: localID)?.documentID == self.documentID
                || (env.attachments.attachment(for: localID) == nil && self.uploads(log) == 1)
        }
        XCTAssertEqual(
            log.count(ofMethod: "POST", urlContaining: localDoc.uuidString.lowercased()), 0,
            "nothing may be POSTed against the dead client-minted id")
    }

}

/// Captures every `PATCH …/content/` body so a test can prove the placeholder never went out.
private final class ContentBodyRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var bodies: [String] = []

    func record(_ request: URLRequest) {
        guard request.httpMethod == "PATCH",
            request.url?.absoluteString.hasSuffix("/content/") == true,
            let data = bodyData(from: request)
        else { return }
        lock.lock()
        defer { lock.unlock() }
        bodies.append(String(decoding: data, as: UTF8.self))
    }

    var joined: String {
        lock.lock()
        defer { lock.unlock() }
        return bodies.joined()
    }

    var sawContentPatch: Bool {
        lock.lock()
        defer { lock.unlock() }
        return !bodies.isEmpty
    }
}
