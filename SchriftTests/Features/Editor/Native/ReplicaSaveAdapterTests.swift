import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class ReplicaSaveAdapterTests: DocumentSaveCoordinatorTestCase {
    private let owner = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    private struct Fixture {
        let client: DocsAPIClient
        let coordinator: DocumentSaveCoordinator
        let drafts: PendingDraftStore
        let listCache: DocumentCacheStore
        let contentCache: DocumentContentCacheStore
        let store: ReplicaStore
        let adapter: ReplicaSaveAdapter
        let scope: ReplicaScope
        let checkpoint: Data
        let update: Data
    }

    /// `extraBlocks` follow the paragraph: an unknown node there leaves the
    /// document with no total Markdown shadow (`markdownShadow` nil).
    private func fixture(extraBlocks: [BlockNoteBlock] = []) throws -> Fixture {
        let scope = ReplicaScope(
            serverOrigin: "https://docs.example.org", ownerUserID: owner, org: "docs", documentID: documentID)
        let checkpoint = BlockNoteYjs.encode(
            [
                BlockNoteBlock(
                    node: "paragraph",
                    props: DocumentEngineTestCase.paragraphProps, runs: [InlineRun("One")], id: "one")
            ] + extraBlocks, clientID: 1)
        let doc = YDoc(clientID: 2)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(checkpoint), origin: .remote)
        let update = try BlockNoteWriter(doc: doc).replaceText(block: "one", range: 0..<0, with: "x")
        let store = ReplicaStore(directory: cacheDirectory.appendingPathComponent("ReplicaDrafts"))
        _ = try store.create(for: scope, checkpoint: checkpoint)
        let adapter = ReplicaSaveAdapter(store: store, scope: scope)
        try adapter.record(
            NativeEditCommand(id: UUID(), baseRevision: 0, blockID: "one", range: 0..<0, replacement: "x"),
            update: update)
        let suite = "ReplicaSaveAdapterTests.\(UUID().uuidString)"
        draftSuiteNames.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        let drafts = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org")
        let listCache = DocumentCacheStore(userDefaults: defaults)
        SignedInUserStore(userDefaults: defaults).remember(owner)
        let contentCache = DocumentContentCacheStore(directory: cacheDirectory)
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: drafts, replicaStore: store, contentCache: contentCache,
            listCache: listCache, backgroundTasks: .noop, sleep: neverSleep)
        return Fixture(
            client: client, coordinator: coordinator, drafts: drafts, listCache: listCache,
            contentCache: contentCache, store: store,
            adapter: adapter, scope: scope, checkpoint: checkpoint, update: update)
    }

    private func stub(
        log: RequestRecorder, bodyStatus: Int = 204, titleStatus: Int = 204, bodyError: URLError? = nil,
        bodyGate: MockURLProtocol.ResponseGate? = nil, titleGate: MockURLProtocol.ResponseGate? = nil,
        responseOwner: UUID? = nil, meGate: MockURLProtocol.ResponseGate? = nil,
        onBody: (@Sendable (URLRequest) -> Void)? = nil
    ) {
        let ownerID = (responseOwner ?? owner).uuidString
        let formatted = Data(
            """
            {"id":"\(documentID.uuidString)","title":"Doc","content":"xOne",
             "created_at":"2026-01-15T10:30:00Z","updated_at":"2026-01-15T10:30:00Z"}
            """.utf8)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let path = request.url?.absoluteString ?? ""  // `URL.path` drops the trailing slash
            if path.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if path.hasSuffix("/users/me/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data("{\"id\":\"\(ownerID)\"}".utf8), error: nil,
                    releasedBy: meGate)
            }
            if request.httpMethod == "PATCH", path.contains("/collaboration/ydoc/") {
                onBody?(request)
                return .init(statusCode: bodyStatus, headers: [:], body: Data(), error: bodyError, releasedBy: bodyGate)
            }
            if request.httpMethod == "PATCH" {
                return .init(statusCode: titleStatus, headers: [:], body: Data(), error: nil, releasedBy: titleGate)
            }
            if path.contains("formatted-content") {
                return .init(statusCode: 200, headers: [:], body: formatted, error: nil)
            }
            return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
        }
    }

    private func enqueue(_ f: Fixture, title: String = "Doc", titleEdited: Bool = false) throws {
        try f.coordinator.enqueueReplica(
            adapter: f.adapter, title: title,
            baseline: DraftBaseline(serverUpdatedAt: Date(timeIntervalSince1970: 1), markdown: "One", title: "Doc"),
            titleEdited: titleEdited)
    }

    private func appendSecond(_ f: Fixture) throws -> Data {
        let doc = YDoc(clientID: 3)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(f.checkpoint), origin: .remote)
        try doc.applyUpdate(YUpdateDecoder.decode(f.update), origin: .remote)
        let update = try BlockNoteWriter(doc: doc).replaceText(block: "one", range: 0..<0, with: "y")
        try f.adapter.record(
            NativeEditCommand(id: UUID(), baseRevision: 1, blockID: "one", range: 0..<0, replacement: "y"),
            update: update)
        return update
    }

    func testJournalAndReferencePrecedeExactDocs6PatchAndAckWaitsForConfirmation() async throws {
        let f = try fixture()
        XCTAssertNil(MockURLProtocol.lastRequest, "journaling itself sends nothing")
        let log = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        defer { gate.open() }
        let expected = f.update
        let path = collaborationYDocPath(org: "docs", documentID: documentID)
        stub(log: log, bodyGate: gate) { request in
            XCTAssertEqual(request.httpMethod, "PATCH")
            XCTAssertEqual(request.url?.path, path)
            let json = try? JSONSerialization.jsonObject(with: bodyData(from: request) ?? Data()) as? [String: String]
            XCTAssertEqual(json, ["update": expected.base64EncodedString()])
            XCTAssertNotNil(request.value(forHTTPHeaderField: "Origin"))
        }
        try enqueue(f)
        XCTAssertNotNil(f.drafts.draft(for: documentID)?.replica)
        await waitUntil { log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/") == 1 }
        XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [expected])
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 0)
        gate.open()
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertNil(f.drafts.draft(for: documentID))
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/content/"), 0)
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 0)
        XCTAssertEqual(log.count(ofMethod: "PATCH"), 1)
    }

    /// Review X1: a cookie handover after `/users/me/` answered, before the
    /// body PATCH: nothing is sent under the new cookies, the save stays
    /// pending with its bytes, and the right account's next attempt sends them.
    func testASignInSwitchAfterTheIdentityCheckSendsNoPatch() async throws {
        let f = try fixture()
        let clock = SignInGenerationClock()
        f.coordinator.signInIsCurrent = { clock.isCurrent() }
        let log = RequestRecorder()
        let me = MockURLProtocol.ResponseGate()
        stub(log: log, meGate: me)
        try enqueue(f)
        await waitUntil { log.count(ofMethod: "GET", urlContaining: "/users/me/") == 1 }
        clock.beginSwitch()
        me.open()
        await waitUntil { f.coordinator.state(for: self.documentID) == .pendingSync }
        XCTAssertEqual(log.count(ofMethod: "PATCH"), 0, "nothing under another account's cookies")
        XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [f.update], "the bytes wait")
        clock.advance()
        f.coordinator.retryReplicaDraft(documentID: documentID)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/"), 1)
    }

    /// Review X1: a handover while the body PATCH is answered: the title
    /// PATCH is not sent, and the save stays pending.
    func testASignInSwitchDuringTheBodySendsNoTitle() async throws {
        let f = try fixture()
        let clock = SignInGenerationClock()
        f.coordinator.signInIsCurrent = { clock.isCurrent() }
        let log = RequestRecorder()
        let body = MockURLProtocol.ResponseGate()
        stub(log: log, bodyGate: body)
        try enqueue(f, titleEdited: true)
        await waitUntil { log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/") == 1 }
        clock.beginSwitch()
        body.open()
        await waitUntil { f.coordinator.state(for: self.documentID) == .pendingSync }
        XCTAssertEqual(log.count(ofMethod: "PATCH"), 1, "no title PATCH")
    }

    /// Review X1, the classic routes too: a save started while a handover is
    /// under way sends nothing and stays pending.
    func testAClassicSaveDuringASignInSwitchSendsNothing() async throws {
        let f = try fixture()
        let clock = SignInGenerationClock()
        f.coordinator.signInIsCurrent = { clock.isCurrent() }
        let log = RequestRecorder()
        stub(log: log)
        clock.beginSwitch()
        let other = UUID()
        f.coordinator.enqueue(documentID: other, title: "t", markdown: "x")
        await waitUntil { f.coordinator.state(for: other) == .pendingSync }
        XCTAssertEqual(log.count(ofMethod: "PATCH"), 0)
    }

    func testOfflineFailureThenReconnectReplaysRawBytes() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log, bodyError: URLError(.notConnectedToInternet))
        try enqueue(f)
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [f.update])
        XCTAssertNotNil(f.drafts.draft(for: documentID)?.replica)
        stub(log: log)
        await f.coordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/"), 2)
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/content/"), 0)
    }

    func testPermissionAndAuthenticationFailuresRetainRawOutboxAndReference() async throws {
        for status in [401, 403, 404] {
            let f = try fixture()
            let log = RequestRecorder()
            stub(log: log, bodyStatus: status)
            try enqueue(f)
            await waitUntil { self.isFailed(f.coordinator.state(for: self.documentID)) }
            XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [f.update])
            XCTAssertNotNil(f.drafts.draft(for: documentID)?.replica)
            XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 0)
            try FileManager.default.removeItem(at: cacheDirectory.appendingPathComponent("ReplicaDrafts"))
            MockURLProtocol.reset()
        }
    }

    func testNewEditDuringTitleRequestKeepsOutboxDraftAndHonestPendingState() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        defer { gate.open() }
        stub(log: log, titleGate: gate)
        try enqueue(f, titleEdited: true)
        await waitUntil { log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/") == 1 }
        XCTAssertNil(try f.store.outbox(for: f.scope), "body is acknowledged before title")
        let second = try appendSecond(f)
        gate.open()
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        XCTAssertNotNil(f.drafts.draft(for: documentID)?.replica)
        XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [second])
        try enqueue(f)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertNil(f.drafts.draft(for: documentID))
    }

    /// Inserts `text` at the start of the block, on top of everything journaled so far.
    private func append(_ text: String, to f: Fixture) throws -> Data {
        let restored = try XCTUnwrap(f.store.restore(for: f.scope))
        let doc = YDoc(clientID: 2)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
        for update in restored.updates { try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote) }
        let update = try BlockNoteWriter(doc: doc).replaceText(block: "one", range: 0..<0, with: text)
        try f.adapter.record(
            NativeEditCommand(
                id: UUID(), baseRevision: restored.manifest.revision, blockID: "one", range: 0..<0, replacement: text),
            update: update)
        return update
    }

    /// Answers the ydoc PATCHes with `statuses` in order (then 204) and records what each carried.
    /// `body` is what the server's document reads as when a replay asks.
    private func stubBodies(_ statuses: [Int], sent: SentUpdates, body: String = "One") {
        let ownerID = owner.uuidString
        let formatted = Data(
            """
            {"id":"\(documentID.uuidString)","title":"Doc","content":"\(body)",
             "created_at":"2026-01-15T10:30:00Z","updated_at":"2026-01-15T10:30:00Z"}
            """.utf8)
        MockURLProtocol.stubHandler = { request in
            let path = request.url?.absoluteString ?? ""  // `URL.path` drops the trailing slash
            if path.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if path.hasSuffix("/users/me/") {
                return .init(statusCode: 200, headers: [:], body: Data("{\"id\":\"\(ownerID)\"}".utf8), error: nil)
            }
            if path.contains("formatted-content") {
                return .init(statusCode: 200, headers: [:], body: formatted, error: nil)
            }
            guard request.httpMethod == "PATCH", path.contains("/collaboration/ydoc/") else {
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            let json = try? JSONSerialization.jsonObject(with: bodyData(from: request) ?? Data()) as? [String: String]
            let index = sent.append(json?["update"].flatMap { Data(base64Encoded: $0) } ?? Data())
            return .init(
                statusCode: index < statuses.count ? statuses[index] : 204, headers: [:], body: Data(), error: nil)
        }
    }

    private final class SentUpdates: @unchecked Sendable {
        private let lock = NSLock()
        private var updates: [Data] = []
        var all: [Data] { lock.withLock { updates } }
        func append(_ update: Data) -> Int {
            lock.withLock {
                updates.append(update)
                return updates.count - 1
            }
        }
    }

    func testACaptureCarriesTheUnsentEditsInOrder() throws {
        let f = try fixture()
        let adapter = ReplicaSaveAdapter(store: f.store, scope: f.scope)
        try f.store.acknowledge(try XCTUnwrap(f.store.outbox(for: f.scope)))
        let updates = [try append("y", to: f), try append("z", to: f)]
        let batch = try XCTUnwrap(adapter.prepare().request.batch)
        XCTAssertEqual(batch.sequences, [2, 3], "the acknowledged edit stays out")
        XCTAssertEqual(batch.updates, updates)
        try f.store.acknowledge(batch)
        XCTAssertNil(try adapter.prepare().request.batch)
    }

    func testADamagedConfirmedEditIsNeverCurrent() throws {
        let f = try fixture()
        let request = try f.adapter.prepare().request
        XCTAssertFalse(f.adapter.isCurrent(request), "an unsent edit remains")
        try f.store.acknowledge(try XCTUnwrap(request.batch))
        XCTAssertTrue(f.adapter.isCurrent(request))
        let file = try XCTUnwrap(f.store.manifest(for: f.scope)).journal[0].file.name
        try Data([0xff]).write(
            to: cacheDirectory.appendingPathComponent("ReplicaDrafts")
                .appendingPathComponent(try f.scope.directoryName()).appendingPathComponent(file))
        XCTAssertFalse(f.adapter.isCurrent(request), "so its draft is kept")
    }

    func testManyOfflineEditsTravelInOneRequest() async throws {
        let f = try fixture()
        var expected = [f.update]
        for _ in 0..<60 { expected.append(try append("y", to: f)) }
        let sent = SentUpdates()
        stubBodies([], sent: sent)
        try enqueue(f)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertEqual(sent.all.count, 1)

        func state(_ updates: [Data]) throws -> Data {
            let doc = YDoc(clientID: 9)
            defer { doc.destroy() }
            for update in [f.checkpoint] + updates {
                try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
            }
            return try YStateEncoder.encodeStateAsUpdate(doc)
        }
        XCTAssertEqual(try state(sent.all), try state(expected), "the server ends with every edit")
    }

    func testAFailurePartwayKeepsOnlyWhatTheServerDidNotConfirm() async throws {
        let f = try fixture()
        // Too large to share a request with what came before.
        let large = try append(String(repeating: "y", count: ReplicaSaveAdapter.requestByteLimit), to: f)
        let sent = SentUpdates()
        // After the first request the server reads as neither the draft nor its baseline.
        stubBodies([204, 503], sent: sent, body: "xOne")
        try enqueue(f)
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(sent.all, [f.update, large])
        XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [large])
        XCTAssertNotNil(f.drafts.draft(for: documentID)?.replica)

        await f.coordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(sent.all, [f.update, large, large], "the confirmed edit is not sent again")
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertNil(f.drafts.draft(for: documentID))
    }

    func testAFailurePartwaySendsTheRestIntoWhatSomeoneElseWroteMeanwhile() async throws {
        let f = try fixture()
        let large = try append(String(repeating: "y", count: ReplicaSaveAdapter.requestByteLimit), to: f)
        let sent = SentUpdates()
        stubBodies([204, 503], sent: sent, body: "Someone else's words")
        try enqueue(f)
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }

        await f.coordinator.syncPendingDrafts()
        XCTAssertNil(f.coordinator.conflict(for: documentID))
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(sent.all, [f.update, large, large], "only the unconfirmed edit is sent again")
        XCTAssertTrue(f.coordinator.hasMergedNotice(documentID: documentID))
        XCTAssertNil(try f.store.outbox(for: f.scope))
    }

    func testSameMarkdownDoesNotAcknowledgeANewerRichRevision() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        defer { gate.open() }
        stub(log: log, titleGate: gate)
        try enqueue(f, titleEdited: true)
        await waitUntil { log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/") == 1 }
        let peer = YDoc(clientID: 3)
        defer { peer.destroy() }
        try peer.applyUpdate(YUpdateDecoder.decode(f.checkpoint), origin: .remote)
        try peer.applyUpdate(YUpdateDecoder.decode(f.update), origin: .remote)
        let before = YBlockProjection.projectedMarkdown(YBlockProjection.project(peer))
        let update = try BlockNoteWriter(doc: peer).setBlockType(
            block: "one", to: "paragraph",
            props: [("textAlignment", .string("center"))])
        // The serializer ends with a newline; what matters is that alignment leaves it unchanged.
        XCTAssertEqual(YBlockProjection.projectedMarkdown(YBlockProjection.project(peer)), before)
        try f.adapter.record(
            NativeEditCommand(id: UUID(), baseRevision: 1, blockID: "one", range: 0..<0, replacement: ""),
            update: update)
        gate.open()
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        XCTAssertNotNil(f.drafts.draft(for: documentID)?.replica)
        XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [update])
        try enqueue(f)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope))
    }

    func testBodyAckSurvivesTitleHalfLandAndRelaunchRetriesOnlyTitle() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log, titleStatus: 500)
        try enqueue(f, title: "Typed", titleEdited: true)
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertEqual(f.drafts.draft(for: documentID)?.lastPushedMarkdown, "xOne\n")
        XCTAssertNotNil(f.drafts.draft(for: documentID)?.replica)
        stub(log: log)
        let relaunched = DocumentSaveCoordinator(
            client: f.client, draftStore: f.drafts, replicaStore: f.store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory), listCache: f.listCache,
            backgroundTasks: .noop, sleep: neverSleep)
        await relaunched.syncPendingDrafts()
        await waitUntil { self.isSaved(relaunched.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/"), 1)
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 2)
    }

    func testConflictsReuseExistingQueueWithoutSending() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log)
        f.coordinator.recordConflict(documentID: documentID, serverUpdatedAt: Date())
        try enqueue(f)
        await f.coordinator.syncPendingDrafts()
        XCTAssertEqual(log.count(ofMethod: "PATCH"), 0)
        XCTAssertNotNil(f.drafts.draft(for: documentID)?.conflictServerUpdatedAt)
        f.coordinator.resolveConflictKeepingLocal(documentID: documentID)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope))
    }

    func testClassicWriterCannotReplaceNativeOwnedDraft() async throws {
        let f = try fixture()
        try enqueue(f)
        let original = f.drafts.draft(for: documentID)
        f.coordinator.enqueue(documentID: documentID, title: "Classic", markdown: "flattened")
        XCTAssertEqual(f.drafts.draft(for: documentID), original)
        XCTAssertNotNil(f.coordinator.pendingSave(documentID: documentID)?.replicaRequest)
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testOldMarkdownDraftAndWrongAccountAreNeverAdoptedOrSent() async throws {
        let f = try fixture()
        f.drafts.save(PendingDraft(documentID: documentID, title: "Old", markdown: "old", updatedAt: Date()))
        do {
            try enqueue(f)
            XCTFail("an old Markdown draft must not be adopted")
        } catch ReplicaSaveError.incompatibleDraft {}
        XCTAssertNil(f.drafts.draft(for: documentID)?.replica)
        XCTAssertNil(MockURLProtocol.lastRequest)
        f.drafts.remove(documentID: documentID)
        let log = RequestRecorder()
        stub(log: log, responseOwner: UUID())
        try enqueue(f)
        await waitUntil { self.isFailed(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH"), 0)
        XCTAssertNotNil(try f.store.outbox(for: f.scope))
    }

    func testCorruptDiskCannotReachNetworkAndShadowMismatchCannotReplay() async throws {
        let f = try fixture()
        try enqueue(f)
        let draft = try XCTUnwrap(f.drafts.draft(for: documentID))
        let reference = try XCTUnwrap(draft.replica)
        f.drafts.save(
            PendingDraft(
                documentID: documentID, title: draft.title, markdown: "changed",
                updatedAt: draft.updatedAt, baseline: draft.baseline, replica: reference))
        let relaunched = DocumentSaveCoordinator(
            client: f.client, draftStore: f.drafts, replicaStore: f.store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory), listCache: f.listCache,
            backgroundTasks: .noop, sleep: neverSleep)
        await relaunched.syncPendingDrafts()
        XCTAssertNil(MockURLProtocol.lastRequest)
        let restore = try XCTUnwrap(f.store.restore(for: f.scope))
        let path = cacheDirectory.appendingPathComponent("ReplicaDrafts")
            .appendingPathComponent(try f.scope.directoryName()).appendingPathComponent(
                restore.manifest.journal[0].file.name)
        try Data([0xff]).write(to: path)
        do {
            try enqueue(f)
            XCTFail("a corrupt journal must not be captured")
        } catch ReplicaStoreError.corrupt {}
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testKeystrokeDuringTitleRequestIsRestampedFromRawAndSentByTheNextPass() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        defer { gate.open() }
        stub(log: log, titleGate: gate)
        try enqueue(f, titleEdited: true)
        await waitUntil { log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/") == 1 }
        let second = try appendSecond(f)
        gate.open()
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        let stale = try XCTUnwrap(f.drafts.draft(for: documentID))
        XCTAssertEqual(stale.replica?.revision, 1, "the draft still names the revision before the keystroke")
        XCTAssertEqual(stale.markdown, "xOne\n")
        XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [second])
        // No editor re-enqueues: the sync pass alone must carry "y" from the journal.
        await f.coordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope), "the second keystroke was sent and acknowledged")
        XCTAssertNil(f.drafts.draft(for: documentID))
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/"), 2)
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/content/"), 0)
        XCTAssertEqual(try f.store.restore(for: f.scope)?.manifest.httpAcknowledgedThrough, 2)
    }

    func testIncompatibleReferenceIsRefusedRatherThanRestamped() throws {
        let f = try fixture()
        let manifest = try XCTUnwrap(f.store.restore(for: f.scope)).manifest
        let current = ReplicaDraftReference(manifest: manifest, markdown: "xOne")
        var older = manifest
        older.revision = 0
        let stale = ReplicaDraftReference(manifest: older, markdown: "One")
        XCTAssertEqual(try f.adapter.prepare(markdown: "One", expected: stale).markdown, "xOne\n")
        let otherScope = ReplicaScope(
            serverOrigin: f.scope.serverOrigin, ownerUserID: UUID(), org: f.scope.org, documentID: documentID)
        let wrongScope = ReplicaDraftReference(
            manifest: ReplicaManifest(
                formatVersion: manifest.formatVersion, scope: otherScope, generation: manifest.generation,
                revision: 0, checkpointSequence: 0, checkpoint: manifest.checkpoint, journal: [], outbox: [],
                httpAcknowledgedThrough: 0, projectionCacheVersion: manifest.projectionCacheVersion),
            markdown: "One")
        let wrongGeneration = ReplicaDraftReference(
            manifest: ReplicaManifest(
                formatVersion: manifest.formatVersion, scope: f.scope, generation: UUID(),
                revision: 0, checkpointSequence: 0, checkpoint: manifest.checkpoint, journal: [], outbox: [],
                httpAcknowledgedThrough: 0, projectionCacheVersion: manifest.projectionCacheVersion),
            markdown: "One")
        var ahead = manifest
        ahead.revision = 2
        for (reference, markdown) in [
            (wrongScope, "One"), (wrongGeneration, "One"),
            (ReplicaDraftReference(manifest: ahead, markdown: "xOne"), "xOne"),
            (stale, "edited shadow"), (current, "edited shadow"),
        ] {
            do {
                _ = try f.adapter.prepare(markdown: markdown, expected: reference)
                XCTFail("an incompatible reference must not be restamped")
            } catch ReplicaSaveError.staleReference {}
        }
    }

    func testFirstCaptureStampsTheRawProjectionNeverACallerShadow() throws {
        let f = try fixture()
        try enqueue(f)
        let draft = try XCTUnwrap(f.drafts.draft(for: documentID))
        XCTAssertEqual(draft.markdown, "xOne\n", "the shadow is projected from the journal")
        XCTAssertEqual(draft.replica?.revision, 1)
        XCTAssertEqual(draft.replica?.matches(markdown: draft.markdown), true)
    }

    func testManualRetryOfAFailedRawDraftSendsThroughTheRawPath() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log, bodyStatus: 403)
        try enqueue(f)
        await waitUntil { self.isFailed(f.coordinator.state(for: self.documentID)) }
        stub(log: log)  // permission restored
        f.coordinator.retryReplicaDraft(documentID: documentID)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertNil(f.drafts.draft(for: documentID))
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/content/"), 0)
    }

    func testRawSaveWritesItsTitleAndShadowIntoTheContentCache() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log)
        try enqueue(f, title: "Updated Native Doc", titleEdited: true)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        let cached = try XCTUnwrap(f.contentCache.content(for: documentID))
        XCTAssertEqual(cached.title, "Updated Native Doc")
        XCTAssertTrue(cached.markdown.contains("xOne"), "expected saved Markdown shadow in content cache")
        XCTAssertNil(cached.serverUpdatedAt, "void native save must leave serverUpdatedAt nil")
        XCTAssertGreaterThanOrEqual(
            f.coordinator.contentCacheWrites, 1,
            "the body a save lands with is what the watch's next send follows")
    }

    func testBodyOnlySaveDoesNotClaimUnconfirmedTitleInCacheOrKnownServerTitles() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log)
        try enqueue(f, title: "Stale Draft Title", titleEdited: false)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 0)
        XCTAssertNil(
            f.coordinator.knownServerTitle(documentID: documentID),
            "body-only save must not record its unsent title as the server's")
        let cachedWithoutServerTitle = try XCTUnwrap(f.contentCache.content(for: documentID))
        XCTAssertNil(
            cachedWithoutServerTitle.title,
            "body-only save must not write an unconfirmed title into the content cache")

        // When a real server title IS known, a body-only save keeps that title in the cache.
        f.coordinator.noteServerTitle(documentID: documentID, title: "Confirmed Server Title")
        _ = try appendSecond(f)
        try enqueue(f, title: "Stale Draft Title", titleEdited: false)
        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/") == 2
                && self.isSaved(f.coordinator.state(for: self.documentID))
        }
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 0)
        XCTAssertEqual(f.coordinator.knownServerTitle(documentID: documentID), "Confirmed Server Title")
        XCTAssertEqual(f.contentCache.content(for: documentID)?.title, "Confirmed Server Title")
    }

    func testLegacyReplicaDraftWithoutHasPendingTitleEditDecodesAndSendsTitle() async throws {
        let f = try fixture()
        let restored = try XCTUnwrap(f.store.restore(for: f.scope))
        let reference = ReplicaDraftReference(manifest: restored.manifest, markdown: "xOne\n")
        // Encode a draft with `hasPendingTitleEdit == nil` (the exact shape written by older builds).
        let legacyDraft = PendingDraft(
            documentID: documentID, title: "Legacy Unsent Rename", markdown: "xOne\n",
            updatedAt: Date(),
            baseline: DraftBaseline(serverUpdatedAt: Date(timeIntervalSince1970: 1), markdown: "One", title: "Doc"),
            replica: reference, ownerUserID: owner, serverOrigin: "https://docs.example.org",
            hasPendingTitleEdit: nil)
        f.drafts.save(legacyDraft)
        XCTAssertNil(f.drafts.draft(for: documentID)?.hasPendingTitleEdit)

        let log = RequestRecorder()
        stub(log: log)
        let relaunched = DocumentSaveCoordinator(
            client: f.client, draftStore: f.drafts, replicaStore: f.store,
            contentCache: f.contentCache, listCache: f.listCache, backgroundTasks: .noop, sleep: neverSleep)
        await relaunched.syncPendingDrafts()
        await waitUntil { self.isSaved(relaunched.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/"), 1)
        XCTAssertEqual(
            log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 1,
            "a legacy replica draft without hasPendingTitleEdit must still send its title")
        XCTAssertEqual(relaunched.knownServerTitle(documentID: documentID), "Legacy Unsent Rename")
    }

    func testRenameStaysStickyAcrossHalfLandBodyEditAndKeepMine() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log, titleStatus: 500)
        try enqueue(f, title: "Sticky Rename", titleEdited: true)
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        XCTAssertNil(try f.store.outbox(for: f.scope), "body landed")
        XCTAssertEqual(f.drafts.draft(for: documentID)?.hasPendingTitleEdit, true)

        // A later body-only edit under a conflict hold must keep the unconfirmed rename sticky.
        f.coordinator.recordConflict(documentID: documentID, serverUpdatedAt: Date(timeIntervalSince1970: 500))
        _ = try appendSecond(f)
        try enqueue(f, title: "Doc", titleEdited: false)
        let heldDraft = try XCTUnwrap(f.drafts.draft(for: documentID))
        XCTAssertEqual(heldDraft.title, "Sticky Rename")
        XCTAssertEqual(heldDraft.hasPendingTitleEdit, true)

        // Resolving conflict with Keep Mine sends both the new body edit and the sticky rename.
        stub(log: log)
        f.coordinator.resolveConflictKeepingLocal(documentID: documentID)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 2)
        XCTAssertEqual(f.coordinator.knownServerTitle(documentID: documentID), "Sticky Rename")
    }

    func testNewerRenameDuringInFlightTitleSaveIsNotMarkedConfirmed() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        let titleGate = MockURLProtocol.ResponseGate()
        defer { titleGate.open() }
        stub(log: log, titleGate: titleGate)

        try enqueue(f, title: "First Rename", titleEdited: true)
        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/") == 1
                && MockURLProtocol.deferredDeliveryCount == 1
        }

        // A second rename arrives while the first title PATCH is still in flight.
        try enqueue(f, title: "Second Rename", titleEdited: true)
        XCTAssertEqual(f.drafts.draft(for: documentID)?.title, "Second Rename")
        XCTAssertEqual(f.drafts.draft(for: documentID)?.hasPendingTitleEdit, true)

        // Release the first title PATCH; the second rename must follow and land.
        titleGate.open()
        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/") == 2
                && self.isSaved(f.coordinator.state(for: self.documentID))
        }
        XCTAssertEqual(f.coordinator.knownServerTitle(documentID: documentID), "Second Rename")
        XCTAssertNil(f.drafts.draft(for: documentID))
    }

    func testRenamingBackWhileTheFirstRenameIsInFlightSurvivesAFailedSend() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        let titleGate = MockURLProtocol.ResponseGate()
        defer { titleGate.open() }
        stub(log: log, titleGate: titleGate)
        try enqueue(f, title: "Renamed", titleEdited: true)
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }

        try enqueue(f, title: "Doc", titleEdited: true)
        stub(log: log, titleStatus: 500)
        titleGate.open()
        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/") == 2
                && self.isPendingSync(f.coordinator.state(for: self.documentID))
        }

        let draft = try XCTUnwrap(f.drafts.draft(for: documentID))
        XCTAssertEqual(draft.title, "Doc")
        XCTAssertEqual(draft.hasPendingTitleEdit, true)
        XCTAssertEqual(draft.baseline?.title, "Renamed", "the server holds the first rename now")
    }

    func testReplayKeepsAWebRenameWhenAnEarlierDraftNeverRenamed() async throws {
        let f = try fixture()
        let restored = try XCTUnwrap(f.store.restore(for: f.scope))
        f.drafts.save(
            PendingDraft(
                documentID: documentID, title: "Before", markdown: "xOne\n", updatedAt: Date(),
                baseline: DraftBaseline(
                    serverUpdatedAt: Date(timeIntervalSince1970: 1), markdown: "One", title: "Before"),
                replica: ReplicaDraftReference(manifest: restored.manifest, markdown: "xOne\n"), ownerUserID: owner,
                serverOrigin: "https://docs.example.org", hasPendingTitleEdit: nil))
        let log = RequestRecorder()
        stub(log: log)

        await f.coordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }

        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/"), 1)
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 0)
        XCTAssertEqual(f.coordinator.knownServerTitle(documentID: documentID), "Doc")
    }

    func testBodyOnlyEditQueuedDuringInFlightTitleSaveDoesNotReSendConfirmedTitle() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        let titleGate = MockURLProtocol.ResponseGate()
        defer { titleGate.open() }
        stub(log: log, titleGate: titleGate)

        try enqueue(f, title: "Confirmed Once", titleEdited: true)
        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/") == 1
                && MockURLProtocol.deferredDeliveryCount == 1
        }

        // While the title PATCH is in flight, a body-only edit queues behind it.
        _ = try appendSecond(f)
        try enqueue(f, title: "Confirmed Once", titleEdited: false)

        // Once the first save confirms the title, the queued follow-up sends only the body.
        titleGate.open()
        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/") == 2
                && self.isSaved(f.coordinator.state(for: self.documentID))
        }
        XCTAssertEqual(
            log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 1,
            "the follow-up body edit must not re-send a title the preceding save already confirmed")
        XCTAssertEqual(f.coordinator.knownServerTitle(documentID: documentID), "Confirmed Once")
    }

    func testKeepMineUnderAnotherAccountLeavesTheNativeDraftAndConflictUntouched() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log)
        f.coordinator.recordConflict(documentID: documentID, serverUpdatedAt: Date(timeIntervalSince1970: 2))
        try enqueue(f)
        let original = try XCTUnwrap(f.drafts.draft(for: documentID))
        SignedInUserStore(userDefaults: f.listCache.userDefaults).remember(UUID())
        f.coordinator.resolveConflictKeepingLocal(documentID: documentID)
        // Not shown to the other account, but kept exactly as it was.
        XCTAssertEqual(f.drafts.allDraftsOfEveryAccount(), [original])
        XCTAssertTrue(self.isFailed(f.coordinator.state(for: documentID)))
        XCTAssertNil(f.coordinator.pendingSave(documentID: documentID), "never shown to the other account")
        do {
            try enqueue(f)
            XCTFail("another account must not queue this raw draft")
        } catch ReplicaSaveError.otherServerOrAccount {}
        XCTAssertEqual(f.drafts.allDraftsOfEveryAccount(), [original])
        XCTAssertEqual(log.count(ofMethod: "PATCH"), 0)
        // The parked save is the owner's: shown to the owner again, never to the other account.
        SignedInUserStore(userDefaults: f.listCache.userDefaults).remember(owner)
        XCTAssertNotNil(f.coordinator.pendingSave(documentID: documentID))
        XCTAssertNotNil(f.coordinator.conflict(for: documentID))
    }

    func testKeepMineReportsAFailedRawCaptureInsteadOfANoOp() throws {
        let f = try fixture()
        f.coordinator.recordConflict(documentID: documentID, serverUpdatedAt: Date(timeIntervalSince1970: 2))
        try enqueue(f)
        // A relaunch rehydrates the conflict without a held save, so keep-mine captures afresh.
        let relaunched = DocumentSaveCoordinator(
            client: f.client, draftStore: f.drafts, replicaStore: f.store,
            contentCache: DocumentContentCacheStore(directory: cacheDirectory), listCache: f.listCache,
            backgroundTasks: .noop, sleep: neverSleep)
        XCTAssertNil(relaunched.pendingSave(documentID: documentID))
        let restore = try XCTUnwrap(f.store.restore(for: f.scope))
        try Data([0xff]).write(
            to: cacheDirectory.appendingPathComponent("ReplicaDrafts")
                .appendingPathComponent(try f.scope.directoryName())
                .appendingPathComponent(restore.manifest.journal[0].file.name))
        relaunched.resolveConflictKeepingLocal(documentID: documentID)
        XCTAssertTrue(self.isFailed(relaunched.state(for: documentID)))
        XCTAssertNotNil(f.drafts.draft(for: documentID)?.replica)
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testAcknowledgedSaveBelowTheThresholdDoesNotReencodeTheDocument() async throws {
        let f = try fixture()
        let log = RequestRecorder()
        stub(log: log)
        try enqueue(f)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        let manifest = try XCTUnwrap(f.store.manifest(for: f.scope))
        XCTAssertTrue(manifest.outbox.isEmpty)
        XCTAssertEqual(manifest.journal.count, 1, "one covered segment is below the threshold")
        XCTAssertEqual(manifest.checkpointSequence, 0)
    }

    func testCompactionCountsOnlyCoveredSegmentsAndKeepsTheProjection() throws {
        let f = try fixture()
        // The fixture already recorded one update; reach the threshold without
        // acknowledging. Compaction would retain every one of these unsent
        // segments, so it must not re-encode the document for nothing.
        for revision in 1..<UInt64(ReplicaSaveAdapter.compactionJournalThreshold) {
            _ = try f.store.append(
                f.update, for: f.scope, commandID: UUID(), baseRevision: revision, origin: .local)
        }
        let before = try XCTUnwrap(f.store.manifest(for: f.scope))
        XCTAssertEqual(before.journal.count, ReplicaSaveAdapter.compactionJournalThreshold)
        XCTAssertFalse(f.adapter.compactIfNeeded())
        XCTAssertEqual(try f.store.manifest(for: f.scope), before)
        // Once the batch is acknowledged, every segment is covered and compacts.
        try f.store.acknowledge(try XCTUnwrap(f.store.outbox(for: f.scope)))
        XCTAssertTrue(f.adapter.compactIfNeeded())
        let restored = try XCTUnwrap(f.store.restore(for: f.scope))
        XCTAssertTrue(restored.manifest.journal.isEmpty)
        XCTAssertEqual(restored.manifest.checkpointSequence, restored.manifest.revision)
        XCTAssertEqual(restored.manifest.generation, before.generation)
        let doc = YDoc(clientID: 0)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
        XCTAssertEqual(YBlockProjection.projectedMarkdown(YBlockProjection.project(doc)), "xOne\n")
    }

    /// A document with no total shadow (an unknown block) must still capture:
    /// a replica draft's markdown is only a fingerprint/display shadow, and the
    /// raw bytes are what the save sends.
    func testACaptureWithoutATotalShadowSucceedsAndSendsTheOutbox() async throws {
        let f = try fixture(extraBlocks: [
            BlockNoteBlock(node: "futureBlock", props: [], runs: [InlineRun("future")], id: "future")
        ])
        let restored = try XCTUnwrap(f.store.restore(for: f.scope))
        let doc = YDoc(clientID: 0)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
        for update in restored.updates { try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote) }
        XCTAssertNil(
            NativeBlockProjection.markdownShadow(doc, interlinkingOrigin: f.scope.serverOrigin),
            "the fixture has no total shadow")
        XCTAssertEqual(
            NativeBlockProjection.lossyMarkdownShadow(doc, interlinkingOrigin: f.scope.serverOrigin), "xOne\n",
            "the lossy shadow keeps what Markdown can spell")

        let log = RequestRecorder()
        stub(log: log)
        try enqueue(f)
        let draft = try XCTUnwrap(f.drafts.draft(for: documentID))
        XCTAssertEqual(draft.markdown, "xOne\n")
        XCTAssertEqual(draft.replica?.matches(markdown: draft.markdown), true)
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/"), 1)
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertNil(f.drafts.draft(for: documentID))
    }

    /// A replica draft's markdown is a lossy shadow when the document has no
    /// total one. The sync pass must never read that as "already on the
    /// server" and drop the draft while its outbox is unsent.
    func testASyncPassNeverDropsAReplicaDraftWhoseLossyShadowIsUnsent() async throws {
        let f = try fixture(extraBlocks: [
            BlockNoteBlock(node: "futureBlock", props: [], runs: [InlineRun("future")], id: "future")
        ])
        let log = RequestRecorder()
        stub(log: log, bodyError: URLError(.notConnectedToInternet))
        // No baseline: rule 3's clock tolerance is the only body rule left, and
        // a server that moved on answers `.discardServerWins`.
        try f.coordinator.enqueueReplica(adapter: f.adapter, title: "Doc")
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        let draft = try XCTUnwrap(f.drafts.draft(for: documentID))
        XCTAssertEqual(draft.markdown, "xOne\n")
        XCTAssertNil(draft.baseline)
        XCTAssertEqual(try f.store.outbox(for: f.scope)?.updates, [f.update])

        let ownerID = owner.uuidString
        let documentIDString = documentID.uuidString
        let patchesBefore = log.count(ofMethod: "PATCH")  // the offline attempt above
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let path = request.url?.absoluteString ?? ""  // `URL.path` drops the trailing slash
            if path.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if path.hasSuffix("/users/me/") {
                return .init(statusCode: 200, headers: [:], body: Data("{\"id\":\"\(ownerID)\"}".utf8), error: nil)
            }
            if path.contains("formatted-content") {
                let body = Data(
                    """
                    {"id":"\(documentIDString)","title":"Doc","content":"Server moved on",
                     "created_at":"2026-01-15T10:30:00Z","updated_at":"2030-01-15T10:30:00Z"}
                    """.utf8)
                return .init(statusCode: 200, headers: [:], body: body, error: nil)
            }
            return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
        }
        await f.coordinator.syncPendingDrafts()
        XCTAssertNil(f.coordinator.conflict(for: documentID))
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH"), patchesBefore + 1, "its bytes are sent, not dropped")
        XCTAssertNil(try f.store.outbox(for: f.scope))
        XCTAssertTrue(f.coordinator.hasMergedNotice(documentID: documentID))
    }

    /// The dangerous half of the same rule: a server body equal to the lossy
    /// shadow is never read as "already synced" — the pass pushes the outbox.
    func testASyncPassWhoseServerBodyEqualsTheLossyShadowSendsTheOutbox() async throws {
        let f = try fixture(extraBlocks: [
            BlockNoteBlock(node: "futureBlock", props: [], runs: [InlineRun("future")], id: "future")
        ])
        let log = RequestRecorder()
        stub(log: log, bodyError: URLError(.notConnectedToInternet))
        try f.coordinator.enqueueReplica(adapter: f.adapter, title: "Doc")
        await waitUntil { self.isPendingSync(f.coordinator.state(for: self.documentID)) }
        let draft = try XCTUnwrap(f.drafts.draft(for: documentID))
        XCTAssertEqual(draft.markdown, "xOne\n")

        let ownerID = owner.uuidString
        let documentIDString = documentID.uuidString
        let patchesBefore = log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/")
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let path = request.url?.absoluteString ?? ""  // `URL.path` drops the trailing slash
            if path.hasSuffix("/config/") {
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            }
            if path.hasSuffix("/users/me/") {
                return .init(statusCode: 200, headers: [:], body: Data("{\"id\":\"\(ownerID)\"}".utf8), error: nil)
            }
            if path.contains("formatted-content") {
                let body = Data(
                    """
                    {"id":"\(documentIDString)","title":"Doc","content":"xOne\\n",
                     "created_at":"2026-01-15T10:30:00Z","updated_at":"2030-01-15T10:30:00Z"}
                    """.utf8)
                return .init(statusCode: 200, headers: [:], body: body, error: nil)
            }
            return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
        }
        await f.coordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(f.coordinator.state(for: self.documentID)) }
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/"), patchesBefore + 1)
        XCTAssertNil(try f.store.outbox(for: f.scope), "the unsent bytes went out")
    }
}
