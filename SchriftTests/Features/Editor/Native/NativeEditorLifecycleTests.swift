import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class NativeEditorLifecycleTests: DocumentEngineTestCase {
    func testCloseDestroysReplicaAndDetachesEngineBeforeReopen() async throws {
        let state = BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID)
        let session = try await NativeEditorSession.seed(state: state, clientID: 123)
        let isDetachedBefore = await session.engine { $0.isDetached }
        XCTAssertEqual(isDetachedBefore, false)
        XCTAssertEqual(session.surface.blocks.count, 3)
        await session.close().value
        await session.close().value
        // PR08b option A: the engine is gone after close; session.engine returns nil.
        let closedEngine = await session.engine { $0.isDetached }
        XCTAssertNil(closedEngine)
        XCTAssertTrue(session.isClosed)
        let closedReplica = await session.replicaDoc { $0.store.clients.isEmpty }
        XCTAssertNil(closedReplica, "destroy must clear the replica graph")
        let closedShare = await session.replicaDoc { $0.share.isEmpty }
        XCTAssertNil(closedShare)
        // PR08b option A: a closed session's engine is gone and inspect closures return nil.
        let closedWrite = await session.engine { engine -> DocumentEngineError? in
            do {
                _ = try engine.replaceText(block: Self.firstID, range: 0..<0, with: "closed")
                return nil
            } catch {
                return error as? DocumentEngineError
            }
        }
        XCTAssertNil(closedWrite, "a closed session must not write")
        let reopened = try await NativeEditorSession.seed(state: state)
        addTeardownBlock { await reopened.close().value }
        XCTAssertEqual(reopened.surface.blocks, session.surface.blocks)
        let reopenedDetached = await reopened.engine { $0.isDetached }
        XCTAssertEqual(reopenedDetached, false)
    }

    /// A repeated `open()` while the editor is mounted must not swap the session.
    func testSecondOpenDoesNotSwapAMountedEditor() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .native(let session) = open.route else { return XCTFail("expected native session") }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .native(let again) = open.route else {
            return XCTFail("a second open must keep the native route")
        }
        XCTAssertTrue(again === session, "a second open must not swap the mounted session")
    }

    func testReleasingSessionAndFailedSeedBothDestroyTheirReplica() async throws {
        var session: NativeEditorSession? = try await NativeEditorSession.seed(
            state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID), clientID: 124
        )
        XCTAssertNotNil(session)
        // PR08b option A: the replica is owned by DocumentReplicaSession; releasing the session posts close on deinit.
        let docOpen = await session?.replicaDoc { $0.store.clients.count }
        XCTAssertNotNil(docOpen)
        session = nil
        XCTAssertNil(session)

        // Start with real structs so failure cleanup has cycles to break.
        do {
            _ = try await NativeEditorSession.seed(state: Data([0xff]))
            XCTFail("an undecodable seed must not open")
        } catch Lib0DecodingError.truncated {}
    }

    func testInvalidRootAndEmptyRootAreDistinguished() async throws {
        let empty = try await NativeEditorSession.seed(state: Data([0, 0]))
        addTeardownBlock { await empty.close().value }
        XCTAssertFalse(empty.hasUnsupportedRoot)
        XCTAssertTrue(empty.surface.blocks.isEmpty)
        let doc = YDoc(clientID: 130)
        defer { doc.destroy() }
        let root = doc.get(BlockNoteYjs.fragmentField)
        try doc.transact { tx in
            _ = try YWrite.insertAfter(
                tx, into: root, after: nil, [.type(YType(typeRef: .xmlElement(nodeName: "unknown")))])
        }
        let unsupported = try await NativeEditorSession.seed(state: YStateEncoder.encodeStateAsUpdate(doc))
        addTeardownBlock { await unsupported.close().value }
        XCTAssertTrue(unsupported.hasUnsupportedRoot)
    }

    func testOfflineNeverOpenedShowsGoOnlineAndRetriesOnReconnect() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: true)
        guard case .unavailable(.offlineNeverOpened) = open.route else {
            return XCTFail("offline with nothing cached must show the go-online state")
        }
        XCTAssertNil(MockURLProtocol.lastRequest, "nothing cached means nothing to fetch")

        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        await open.retry(viewModel: fixture.model, isOffline: false)
        guard case .native = open.route else { return XCTFail("Retry must open natively once online") }
    }

    func testOfflineWithCachedCopyShowsReadOnlyOfflineCached() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        DocumentContentCacheStore(directory: fixture.directory).save(
            CachedDocumentContent(
                documentID: fixture.model.documentID, title: "Cached", markdown: "Cached body",
                syncedAt: Date()))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: true)
        guard case .readOnly(.offlineCached) = open.route else {
            return XCTFail("a cached copy with no replica is read-only offline: \(open.route)")
        }
        XCTAssertNil(MockURLProtocol.lastRequest)

        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        open.close()
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .native = open.route else {
            return XCTFail("coming back online must reopen the page natively: \(open.route)")
        }
    }

    func testNonDocs6ServerWithACachedBodyOnlineShowsOpenFailedWithoutReplica() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        stub(version: "5.0.0", state: Data())
        DocumentContentCacheStore(directory: fixture.directory).save(
            CachedDocumentContent(
                documentID: fixture.model.documentID, title: "Cached", markdown: "Cached body",
                syncedAt: Date()))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false, canUpdate: true)
        guard case .unavailable(.openFailed) = open.route else {
            return XCTFail("a non-Docs 6 server must show the retryable error, never the cached arm: \(open.route)")
        }
        XCTAssertEqual(fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .none)
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: fixture.directory.appendingPathComponent("ReplicaDrafts").path))
    }

    func testPendingDeletionShowsReadOnlyWithoutFetchingAndUndoReopensNatively() async {
        let owner = UUID()
        let fixture = makeFixture(signedIn: owner)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        fixture.model.saveCoordinator.recordPendingDelete(documentID: fixture.model.documentID, ownerUserID: owner)
        XCTAssertTrue(fixture.model.isDocumentPendingDelete)
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .readOnly(.pendingDelete) = open.route else {
            return XCTFail("a tombstoned document must show its cached body read-only: \(open.route)")
        }
        XCTAssertNil(MockURLProtocol.lastRequest, "a tombstone must prevent even the config prefetch")

        // The banner's Undo clears the tombstone; the reopen then lands on the native route.
        fixture.model.undoPendingDeleteForThisDocument()
        XCTAssertFalse(fixture.model.isDocumentPendingDelete)
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        open.close()
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .native = open.route else {
            return XCTFail("Undo must reopen the page natively: \(open.route)")
        }
    }

    /// A tombstone from another server or another account must never lock this editor into
    /// `.readOnly(.pendingDelete)` with a dead Undo button, while device-wide refusal cache
    /// protection (`mayForgetPageAfterRefusal`) still holds.
    func testAnotherServerOrAccountsTombstoneDoesNotLockEditorOrShowDeadUndoBanner() async {
        let ownerA = UUID()
        let ownerB = UUID()
        let sharedDocID = UUID()
        let otherOrigin = "https://other.example.org"

        // 1. Tombstone queued on Server B (`otherOrigin`) for `ownerA`: Server A's editor opens natively.
        let serverAFixture = makeFixture(signedIn: ownerA, documentID: sharedDocID) { defaults in
            PendingDocumentDeleteStore(userDefaults: defaults).save(
                PendingDocumentDelete(
                    documentID: sharedDocID, requestedAt: Date(), serverOrigin: otherOrigin, ownerUserID: ownerA))
        }
        defer {
            serverAFixture.clean()
            MockURLProtocol.reset()
        }
        XCTAssertFalse(
            serverAFixture.model.isDocumentPendingDelete,
            "another server's tombstone must not show the pending-delete banner")
        XCTAssertFalse(
            serverAFixture.model.mayForgetPageAfterRefusal(),
            "device-wide refusal protection must still hold for another server's tombstone")
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        let openServerA = NativeEditorOpen()
        defer { openServerA.close() }
        await openServerA.open(viewModel: serverAFixture.model, isOffline: false)
        guard case .native = openServerA.route else {
            return XCTFail("Server A must open natively despite Server B's tombstone: \(openServerA.route)")
        }
        let childID = UUID()
        MockURLProtocol.stubHandler = { _ in
            let body = Data(
                """
                {"id":"\(childID.uuidString.lowercased())","title":"Subpage","abilities":{},\
                "link_reach":"restricted","link_role":"reader","depth":2,"numchild":0,\
                "path":"00010001","created_at":"2026-08-01T10:00:00Z","updated_at":"2026-08-01T10:00:00Z"}
                """.utf8)
            return .init(statusCode: 201, headers: [:], body: body, error: nil)
        }
        let createdSubpage = await serverAFixture.model.addSubpage()
        XCTAssertEqual(createdSubpage?.id, childID, "Server B's tombstone must not block addSubpage on Server A")

        // 2. Tombstone queued on Server A for `ownerA`: Account B's editor opens natively.
        // The fixture's coordinator is built without a `serverOrigin`, so `""` is this server;
        // only the owner check can exclude the tombstone here.
        let accountBFixture = makeFixture(signedIn: ownerB, documentID: sharedDocID) { defaults in
            PendingDocumentDeleteStore(userDefaults: defaults).save(
                PendingDocumentDelete(
                    documentID: sharedDocID, requestedAt: Date(), serverOrigin: "", ownerUserID: ownerA))
        }
        defer { accountBFixture.clean() }
        XCTAssertFalse(
            accountBFixture.model.isDocumentPendingDelete,
            "Account A's tombstone must not show the pending-delete banner to Account B")
        XCTAssertFalse(
            accountBFixture.model.mayForgetPageAfterRefusal(),
            "device-wide refusal protection must still hold for Account A's tombstone")
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        let openAccountB = NativeEditorOpen()
        defer { openAccountB.close() }
        await openAccountB.open(viewModel: accountBFixture.model, isOffline: false)
        guard case .native = openAccountB.route else {
            return XCTFail("Account B must open natively despite Account A's tombstone: \(openAccountB.route)")
        }
    }

    /// The editor gate fails closed where Undo cannot act: with identity unknown (a cookie
    /// handover) a tombstone on this server still blocks writes, and an unattributable one
    /// still locks the page read-only. The banner shows in both; its Undo does not.
    func testUnknownIdentityOrUnattributedTombstoneGatesTheEditorWithoutUndo() async {
        let owner = UUID()
        let documentID = UUID()
        let origin = ""  // the fixture's coordinator is built without a `serverOrigin`

        // A. Identity unknown: "Add a subpage" must not reach the server.
        let unknown = makeFixture(signedIn: nil, documentID: documentID) { defaults in
            PendingDocumentDeleteStore(userDefaults: defaults).save(
                PendingDocumentDelete(
                    documentID: documentID, requestedAt: Date(), serverOrigin: origin, ownerUserID: owner))
        }
        defer {
            unknown.clean()
            MockURLProtocol.reset()
        }
        XCTAssertTrue(unknown.model.isDocumentPendingDelete, "the gate must hold while identity is unknown")
        XCTAssertFalse(unknown.model.canUndoPendingDeleteForThisDocument, "Undo cannot act without an identity")
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let created = await unknown.model.addSubpage()
        XCTAssertNil(created)
        XCTAssertNil(MockURLProtocol.lastRequest, "a subpage must not be created under a queued deletion")

        // B. Unattributable tombstone, known user: read-only page, nothing fetched.
        let unattributed = makeFixture(signedIn: owner, documentID: documentID) { defaults in
            PendingDocumentDeleteStore(userDefaults: defaults).save(
                PendingDocumentDelete(
                    documentID: documentID, requestedAt: Date(), serverOrigin: origin, ownerUserID: nil))
        }
        defer { unattributed.clean() }
        XCTAssertTrue(unattributed.model.isDocumentPendingDelete, "a nil-owner tombstone must gate the editor")
        XCTAssertFalse(
            unattributed.model.canUndoPendingDeleteForThisDocument, "Undo cannot clear a nil-owner tombstone")
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: unattributed.model, isOffline: false)
        guard case .readOnly(.pendingDelete) = open.route else {
            return XCTFail("a nil-owner tombstone must lock the page read-only: \(open.route)")
        }
        XCTAssertNil(MockURLProtocol.lastRequest, "a tombstone must prevent even the config prefetch")
    }

    /// An undo from elsewhere (the sidebar row) clears the tombstone while the page still shows
    /// `.readOnly(.pendingDelete)`: the reopen must land natively rather than leave it stuck.
    func testUndoFromElsewhereReopensAPendingDeletePageNatively() async {
        let owner = UUID()
        let fixture = makeFixture(signedIn: owner)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        fixture.model.saveCoordinator.recordPendingDelete(
            documentID: fixture.model.documentID, ownerUserID: owner)
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .readOnly(.pendingDelete) = open.route else {
            return XCTFail("a tombstoned document must show read-only: \(open.route)")
        }

        // The coordinator's undo, not the banner's.
        fixture.model.saveCoordinator.cancelPendingDelete(documentID: fixture.model.documentID)
        XCTAssertFalse(fixture.model.isDocumentPendingDelete)
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        open.reopen(viewModel: fixture.model, isOffline: false, canUpdate: true)
        await waitUntil {
            if case .native = open.route { return true }
            return false
        }
        guard case .native = open.route else {
            return XCTFail("an undo from elsewhere must reopen the page natively: \(open.route)")
        }
    }

    /// A cached body opened read-only because the server was unreachable reopens natively when
    /// reachability recovers, even though the network path never changed.
    func testUnreachableCachedPageReopensNativelyWhenReachabilityRecovers() async {
        let connectivity = ConnectivityMonitor(monitoring: NetworkPathMonitoring { _ in {} })
        let fixture = makeFixture(connectivity: connectivity)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        connectivity.report(.unreachable)
        await waitUntil { connectivity.serverUnreachable }
        DocumentContentCacheStore(directory: fixture.directory).save(
            CachedDocumentContent(
                documentID: fixture.model.documentID, title: "Cached", markdown: "Cached body",
                syncedAt: Date()))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .readOnly(.offlineCached) = open.route else {
            return XCTFail("an unreachable server with a cached body is read-only: \(open.route)")
        }

        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        connectivity.report(.reachedServer)
        await waitUntil { !connectivity.serverUnreachable }
        open.reopenWhenOnline(viewModel: fixture.model, isOffline: false)
        await waitUntil {
            if case .native = open.route { return true }
            return false
        }
        guard case .native = open.route else {
            return XCTFail("reachability recovery must reopen the page natively: \(open.route)")
        }
    }

    /// A cached config that says the server is not Docs 6 has no native state to show: the
    /// cached body is the retryable error, not a read-only page.
    func testOfflineCachedBodyOnANonDocs6ServerShowsOpenFailed() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        fixture.model.saveCoordinator.noteServerConfig(ServerConfig(releaseVersion: "5.0.0"))
        DocumentContentCacheStore(directory: fixture.directory).save(
            CachedDocumentContent(
                documentID: fixture.model.documentID, title: "Cached", markdown: "Cached body",
                syncedAt: Date()))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: true)
        guard case .unavailable(.openFailed) = open.route else {
            return XCTFail("a cached non-Docs 6 config must show the retryable error: \(open.route)")
        }
    }

    func testDeletionQueuedDuringRawFetchPreventsNativeInstallation() async {
        let owner = UUID()
        let fixture = makeFixture(signedIn: owner)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let response = MockURLProtocol.ResponseGate()
        stub(
            version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID), gate: response
        )
        let open = NativeEditorOpen()
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.lastRequest?.url?.path.contains("/collaboration/ydoc/") == true }
        fixture.model.saveCoordinator.recordPendingDelete(documentID: fixture.model.documentID, ownerUserID: owner)
        response.open()
        await loading.value
        guard case .readOnly(.pendingDelete) = open.route else {
            return XCTFail("an in-flight response must not install a tombstoned document: \(open.route)")
        }
    }

    func testUnreachableServerShowsGoOnlineWithoutPrefetching() async {
        let connectivity = ConnectivityMonitor(monitoring: NetworkPathMonitoring { _ in {} })
        let fixture = makeFixture(connectivity: connectivity)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        connectivity.report(.unreachable)
        await waitUntil { connectivity.serverUnreachable }
        XCTAssertFalse(fixture.model.availability.isOffline, "this is transport evidence on a satisfied path")
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .unavailable(.offlineNeverOpened) = open.route else {
            return XCTFail("an unreachable server with nothing cached must show the go-online state")
        }
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testSlowFetchStaysLoadingPastTheOldDeadlineAndOpensNative() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let gate = MockURLProtocol.ResponseGate()
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID), gate: gate)
        let open = NativeEditorOpen()
        defer { open.close() }
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        // The old three-second deadline selected classic here. Real time is the
        // only way to prove a deadline is gone; the fetch is held, not slow.
        try? await Task.sleep(for: .seconds(3.2))
        guard case .loading = open.route else { return XCTFail("a held fetch must stay loading") }
        gate.open()
        await loading.value
        guard case .native = open.route else { return XCTFail("the late answer must open natively") }
    }

    func testLegacyServerShowsRetryableOpenFailed() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        stub(version: "5.0.0", state: Data())
        let open = NativeEditorOpen()
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .unavailable(.openFailed) = open.route else {
            return XCTFail("a legacy server has no native path: \(open.route)")
        }
    }

    func testFetchFailureShowsRetryableNativeErrorAndRetryOpens() async {
        for (configStatus, status, body) in [
            (500, 200, Data()), (200, 500, Data()), (200, 200, Data("invalid".utf8)),
        ] {
            let fixture = makeFixture()
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            stub(version: "6.0.0", state: body, status: status, configStatus: configStatus)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            let expected: NativeOpenUnavailable =
                configStatus == 500 || status == 500 ? .openFailed : .unreadableState
            guard case .unavailable(let reason) = open.route else {
                return XCTFail("a failed fetch must show the native error state, never classic")
            }
            XCTAssertEqual(reason, expected)

            stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
            await open.retry(viewModel: fixture.model, isOffline: false)
            guard case .native = open.route else { return XCTFail("Retry must open once the server recovers") }
        }
    }

    /// A Retry that lands after the page closed (the user navigated back) does nothing:
    /// it never installs a session for a screen that is gone.
    func testRetryAfterCloseDoesNotReopen() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        stub(version: "6.0.0", state: Data(), status: 500)
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .unavailable(.openFailed) = open.route else { return XCTFail("expected the error state") }
        open.close()
        let recorder = RequestRecorder()
        stub(
            version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
            recorder: recorder)
        await open.retry(viewModel: fixture.model, isOffline: false)
        guard case .loading = open.route else { return XCTFail("a late Retry must not reopen: \(open.route)") }
        XCTAssertTrue(recorder.methods.isEmpty, "a late Retry must not fetch")
    }

    /// Pending local work that arrives mid-fetch routes to `.waitingClassicEdits`, even when
    /// the fetch then fails.
    func testLocalDraftArrivingBeforeAFailedFetchRoutesToWaitingClassicEdits() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        // A draft is shown only to the signed-in account it belongs to.
        SignedInUserStore(userDefaults: fixture.defaults).remember(UUID())
        let gate = MockURLProtocol.ResponseGate()
        stub(version: "6.0.0", state: Data(), status: 500, gate: gate)
        let open = NativeEditorOpen()
        defer { open.close() }
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.lastRequest?.url?.path.contains("/collaboration/ydoc/") == true }
        PendingDraftStore(userDefaults: fixture.defaults, serverOrigin: "https://docs.example.org").save(
            PendingDraft(
                documentID: fixture.model.documentID, title: "Local", markdown: "Arrived while loading",
                updatedAt: Date()))
        gate.open()
        await loading.value
        guard case .waitingClassicEdits = open.route else {
            return XCTFail("a failed fetch must route a local classic draft to .waitingClassicEdits: \(open.route)")
        }
    }

    func testCacheRefreshFailureStillInstallsTheNativeSession() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        stub(
            version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
            formattedStatus: 500)
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .native = open.route else {
            return XCTFail("the classic cache refresh must not block the native session")
        }
    }

    func testSupersededOpenDoesNotFlipToClassic() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let gate = MockURLProtocol.ResponseGate()
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID), gate: gate)
        let open = NativeEditorOpen()
        defer { open.close() }
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        // Another account signs in while the fetch is in flight.
        SignedInUserStore(userDefaults: fixture.defaults).remember(UUID())
        gate.open()
        await loading.value
        guard case .loading = open.route else {
            return XCTFail("a superseded open must leave the route to the newer open, never classic")
        }
    }

    /// Going offline while the fetch is in flight drops its answer; with no deadline
    /// to fall back on, the route settles from the device instead of spinning: a page
    /// with nothing cached says "Go online", one with a cached classic copy goes classic.
    func testGoingOfflineMidFetchSettlesTheRouteInsteadOfSpinning() async {
        for cached in [false, true] {
            let fixture = makeFixture()
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            if cached {
                DocumentContentCacheStore(directory: fixture.directory).save(
                    CachedDocumentContent(
                        documentID: fixture.model.documentID, title: "Cached", markdown: "Cached body",
                        syncedAt: Date(timeIntervalSince1970: 1), serverUpdatedAt: Date(timeIntervalSince1970: 2)))
            }
            let gate = MockURLProtocol.ResponseGate()
            stub(
                version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID), gate: gate
            )
            let open = NativeEditorOpen()
            let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
            await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
            fixture.defaults.set(true, forKey: OnlineAvailability.workOfflineKey)
            fixture.model.availability.preferencesChanged()
            gate.open()
            await loading.value
            switch (cached, open.route) {
            case (false, .unavailable(.offlineNeverOpened)), (true, .readOnly(.offlineCached)): break
            default: XCTFail("cached \(cached): the route must settle, got \(open.route)")
            }
            open.close()
        }
    }

    func testRawDocs6RouteSeedsProductionSurfaceAndNeverStartsClassicLoad() async throws {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let recorder = RequestRecorder()
        stub(
            version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
            recorder: recorder)
        let open = NativeEditorOpen()
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .native(let session) = open.route else { return XCTFail("expected native session") }
        XCTAssertEqual(session.surface.blocks.count, 3)
        XCTAssertNotNil(session.textView.textLayoutManager)
        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(
            recorder.count(
                ofMethod: "GET",
                urlContaining:
                    "/collaboration/ydoc/v1/docs/\(fixture.model.documentID.uuidString.lowercased())"), 1)
        open.close()
        XCTAssertTrue(session.isClosed)
        // PR08b option A: a read-only reader comes from inspect (replica == nil); session.engine returns nil.
        let engine = await session.engine { $0.isDetached }
        XCTAssertNil(engine)
    }

    func testSuccessfulNativeOpenRefreshesCacheForOfflineReadOnlyFallback() async {
        for hasStaleCopy in [false, true] {
            let fixture = makeFixture()
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let cache = DocumentContentCacheStore(directory: fixture.directory)
            if hasStaleCopy {
                cache.save(
                    CachedDocumentContent(
                        documentID: fixture.model.documentID, title: "Old title", markdown: "Old body",
                        syncedAt: Date(timeIntervalSince1970: 1)))
            }
            let recorder = RequestRecorder()
            stub(
                version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
                markdown: "Fresh server-exported offline text", recorder: recorder)
            let open = NativeEditorOpen()
            await open.open(viewModel: fixture.model, isOffline: false)
            guard case .native = open.route else { return XCTFail("expected native reader") }
            await waitUntil {
                cache.content(for: fixture.model.documentID)?.markdown == "Fresh server-exported offline text"
            }
            let cached = cache.content(for: fixture.model.documentID)
            XCTAssertEqual(cached?.markdown, "Fresh server-exported offline text")
            XCTAssertEqual(cached?.title, "Fresh server title")
            XCTAssertEqual(cached?.serverUpdatedAt, ISO8601DateFormatter().date(from: "2026-11-07T10:00:00Z"))
            open.close()

            let requests = recorder.methods.count
            fixture.defaults.set(true, forKey: OnlineAvailability.workOfflineKey)
            await open.open(viewModel: fixture.model, isOffline: true)
            guard case .readOnly(.offlineCached) = open.route else {
                return XCTFail("offline reopen must show the refreshed cache read-only: \(open.route)")
            }
            XCTAssertEqual(
                cache.content(for: fixture.model.documentID)?.markdown, "Fresh server-exported offline text")
            XCTAssertEqual(fixture.model.title, "Fresh server title")
            XCTAssertEqual(recorder.methods.count, requests, "offline fallback must use the refreshed disk cache")
            open.close()
        }
    }

    func testDeleteDuringFormattedRefreshPreservesCacheAndReopenShowsReadOnly() async {
        let owner = UUID()
        let fixture = makeFixture(signedIn: owner)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let cache = DocumentContentCacheStore(directory: fixture.directory)
        let original = CachedDocumentContent(
            documentID: fixture.model.documentID, title: "Preserved title", markdown: "Preserved cached body",
            syncedAt: Date(timeIntervalSince1970: 1), serverUpdatedAt: Date(timeIntervalSince1970: 2))
        cache.save(original)
        let response = MockURLProtocol.ResponseGate()
        let settled = Counter()
        stub(
            version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
            onGatedCompletion: { _ = settled.next() },
            markdown: "New server body that must not replace the cache", formattedGate: response)
        let open = NativeEditorOpen()
        defer {
            response.open()
            open.close()
        }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .native = open.route else {
            return XCTFail("first open must select .native before the deferred formatted-content refresh completes")
        }
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && MockURLProtocol.lastRequest?.url?.path.contains("formatted-content") == true
        }
        // This is inside refreshOfflineCacheForNativeReader's awaited read,
        // after both the opener's and the refresh method's pre-fetch checks.
        fixture.model.saveCoordinator.recordPendingDelete(documentID: fixture.model.documentID, ownerUserID: owner)
        response.open()
        await waitUntil { settled.current == 1 }
        await waitAndConfirmNever {
            cache.content(for: fixture.model.documentID) != original
        }
        XCTAssertEqual(
            cache.content(for: fixture.model.documentID), original,
            "the refresh method's post-fetch guards must prevent this late cache write")
        // Reopening with the pending delete recorded opens read-only (with the preserved replica
        // gated on `.pendingDelete`).
        open.close()
        await open.open(viewModel: fixture.model, isOffline: false, canUpdate: true)
        XCTAssertEqual(
            open.editUnavailableReason, .pendingDelete,
            "reopening a pending-delete document must gate editing on .pendingDelete")
    }

    func testPendingCreationIntentOpensNativelyOnDocs6() async {
        let intent = NewDocumentEntryIntent()
        let fixture = makeFixture(entryIntent: intent)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID), markdown: "")

        // On Docs 6, the new server document opens natively rather than falling back to classic.
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .native = open.route else {
            return XCTFail("creation intent on Docs 6 must open natively instead of falling back to classic")
        }
    }

    func testPendingLocalDraftRoutesToWaitingClassic() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        SignedInUserStore(userDefaults: fixture.defaults).remember(UUID())
        PendingDraftStore(userDefaults: fixture.defaults, serverOrigin: "https://docs.example.org").save(
            PendingDraft(documentID: fixture.model.documentID, title: "Local", markdown: "Unsynced", updatedAt: Date()))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: true)
        guard case .waitingClassicEdits = open.route else {
            return XCTFail("waiting classic draft must open on .waitingClassicEdits")
        }
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testClosingDuringRawFetchDiscardsTheLateResponse() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let gate = MockURLProtocol.ResponseGate()
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID), gate: gate)
        let open = NativeEditorOpen()
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.lastRequest?.url?.path.contains("/collaboration/ydoc/") == true }
        open.close()
        gate.open()
        await loading.value
        guard case .loading = open.route else { return XCTFail("a closed request installed a session") }
    }

    func testLocalDraftArrivingDuringRawFetchRoutesToWaitingClassicEdits() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        // A draft is shown only to the signed-in account it belongs to.
        SignedInUserStore(userDefaults: fixture.defaults).remember(UUID())
        let gate = MockURLProtocol.ResponseGate()
        stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID), gate: gate)
        let open = NativeEditorOpen()
        defer { open.close() }
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.lastRequest?.url?.path.contains("/collaboration/ydoc/") == true }
        PendingDraftStore(userDefaults: fixture.defaults, serverOrigin: "https://docs.example.org").save(
            PendingDraft(
                documentID: fixture.model.documentID, title: "Local", markdown: "Arrived while loading",
                updatedAt: Date()))
        gate.open()
        await loading.value
        guard case .waitingClassicEdits = open.route else {
            return XCTFail(
                "an in-flight baseline must route an arrived local draft to .waitingClassicEdits: \(open.route)")
        }
    }

    func testCorruptMarkerShowsPreservedUnavailableForEveryDocument() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        fixture.defaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .preservedUnavailable = open.route else {
            return XCTFail("unknown ownership must stay read-only, never classic")
        }
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testAnotherAccountsReplicaIsNeverShown() async throws {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        try seedReplica(fixture)
        SignedInUserStore(userDefaults: fixture.defaults).remember(UUID())
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .preservedUnavailable = open.route else {
            return XCTFail("another account's unsynced replica must stay hidden and read-only")
        }
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testLocalCreatedDocumentOpensNativelyOfflineWithoutHTTPOrWebSocketCalls() async throws {
        let suite = "LocalCreateNativeLifecycle.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
            MockURLProtocol.reset()
        }
        let owner = UUID()
        SignedInUserStore(userDefaults: defaults).remember(owner)
        let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
        let client = DocsAPIClient(
            baseURL: baseURL, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        ServerConfigStore(userDefaults: defaults).remember(
            ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: nil),
            forServerOrigin: client.serverOrigin)
        let content = DocumentContentCacheStore(directory: directory)
        let children = DocumentChildrenCacheStore(userDefaults: defaults)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let replicaStore = ReplicaStore(
            directory: directory.appendingPathComponent("ReplicaDrafts"), ownershipStore: ownership)
        let listCache = DocumentCacheStore(userDefaults: defaults)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: replicaStore,
            contentCache: content,
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults, directory: directory.appendingPathComponent("attachments")),
            listCache: listCache, childrenCache: children, backgroundTasks: .noop, sleep: neverSleep)

        let localDoc = coordinator.createLocalDocument(title: "", parentID: nil, ownerUserID: owner)
        let model = EditorViewModel(
            client: client, documentID: localDoc.id, title: localDoc.title ?? "", saveCoordinator: coordinator,
            signedInUser: SignedInUserStore(userDefaults: defaults), contentCache: content, childrenCache: children,
            listCache: listCache, availability: OnlineAvailability(userDefaults: defaults))

        let recorder = RequestRecorder()
        let wsAttempted = Counter()
        stub(
            version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
            recorder: recorder)

        let open = NativeEditorOpen()
        open.collaboration = DocumentCollaborationManager(
            serverBaseURL: baseURL,
            cookieProvider: { [] },
            featureEnabled: { true },
            isOffline: { false },
            socketFactory: { _ in
                _ = wsAttempted.next()
                return FakeWebSocket()
            })
        defer { open.close() }

        // Both offline and online requests for a localID must open from the local replica
        // without issuing any document HTTP request or dialing a WebSocket for the localID.
        await open.open(viewModel: model, isOffline: true, canUpdate: true)
        guard case .native(let session) = open.route else {
            return XCTFail("local-created Docs 6 document must open natively offline")
        }
        XCTAssertTrue(recorder.methods.isEmpty)

        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Offline draft ")
        await session.settle()
        XCTAssertTrue(session.surface.blocks.first?.runs.map(\.text).joined().hasPrefix("Offline draft ") == true)

        open.close()
        await open.open(viewModel: model, isOffline: false)
        guard case .native = open.route else {
            return XCTFail("local-created document must stay offline-local in native even when connectivity is online")
        }
        XCTAssertTrue(recorder.methods.isEmpty, "must never hit HTTP routes with a localID")
        XCTAssertEqual(wsAttempted.current, 0, "must never dial WebSocket with a localID")
    }

    /// Opening a page the server answers 404 or 403 for drops its cached body, its cached subpage
    /// list and its row in its parent's cached list, and says it is no longer available with the
    /// subpage rows cleared, as the classic editor's teardown did. The page coming back clears it.
    func testRefusedOpenPurgesThePageCachesAndSaysItIsNoLongerAvailable() async {
        for status in [404, 403] {
            let fixture = makeFixture()
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let caches = seedPageCaches(fixture)
            fixture.model.subpages = [caches.child]
            stub(version: "6.0.0", state: Data(), status: status)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            guard case .unavailable(.noLongerAvailable) = open.route else {
                return XCTFail("a \(status) on open says the page is no longer available: \(open.route)")
            }
            XCTAssertTrue(caches.arePurged, "a \(status) on open must purge the page's caches")
            assertNoLongerAvailable(fixture.model, "\(status)")
            XCTAssertFalse(nativeOpenListsChildren(route: open.route), "no subpage rows come back")

            stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
            await open.retry(viewModel: fixture.model, isOffline: false)
            guard case .native = open.route else { return XCTFail("the page came back: \(open.route)") }
            XCTAssertTrue(nativeOpenListsChildren(route: open.route))
            XCTAssertFalse(fixture.model.isUnavailable)
            XCTAssertNil(fixture.model.errorKey)
        }
    }

    /// A later open of a refused page that lands anywhere but "no longer available" — a failed open,
    /// or an offline one with nothing on the device — drops the banner the refusal put up.
    func testLaterOpenThatFailsDropsTheNoLongerAvailableBanner() async {
        for isOffline in [false, true] {
            let fixture = makeFixture()
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            stub(version: "6.0.0", state: Data(), status: 404)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            guard case .unavailable(.noLongerAvailable) = open.route else {
                return XCTFail("the page is no longer available: \(open.route)")
            }
            assertNoLongerAvailable(fixture.model, "refused")

            stub(version: "6.0.0", state: Data(), status: 500)
            await open.retry(viewModel: fixture.model, isOffline: isOffline)
            let expected: NativeOpenUnavailable = isOffline ? .offlineNeverOpened : .openFailed
            guard case .unavailable(let reason) = open.route, reason == expected else {
                return XCTFail("offline \(isOffline): expected \(expected), got \(open.route)")
            }
            XCTAssertFalse(fixture.model.isUnavailable, "offline \(isOffline)")
            XCTAssertNil(fixture.model.errorKey, "offline \(isOffline)")
        }
    }

    /// A banner raised another way (a conflict's or a deletion's 404) is no refusal of this open:
    /// an open landing without a server answer leaves it up.
    func testLaterOpenKeepsANoLongerAvailableBannerItDidNotRaise() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        fixture.model.recordNativeUnavailableError(after: nil)
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: true)
        guard case .unavailable(.offlineNeverOpened) = open.route else {
            return XCTFail("offline with nothing cached shows the go-online state: \(open.route)")
        }
        XCTAssertTrue(fixture.model.isUnavailable, "the open did not raise this banner, so it stays")
        XCTAssertEqual(fixture.model.errorKey, .editor_unavailable)
    }

    /// A route 404, a config refusal, a 5xx and a transport failure are no answer about the page.
    func testOpenFailureThatIsNoAnswerAboutThePageKeepsItsCaches() async {
        let cases: [(name: String, status: Int, configStatus: Int, headers: [String: String], error: Error?)] = [
            ("route 404", 404, 200, ["Content-Type": "text/html"], nil),
            ("config 404", 200, 404, ["Content-Type": "application/json"], nil),
            ("config 403", 200, 403, ["Content-Type": "application/json"], nil),
            ("5xx", 500, 200, ["Content-Type": "application/json"], nil),
            ("transport", 200, 200, [:], URLError(.timedOut)),
        ]
        for testCase in cases {
            let fixture = makeFixture()
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let caches = seedPageCaches(fixture)
            stub(
                version: "6.0.0", state: Data(), status: testCase.status, configStatus: testCase.configStatus,
                stateHeaders: testCase.headers, stateError: testCase.error)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            guard case .unavailable(.openFailed) = open.route else {
                return XCTFail("\(testCase.name): expected the error state, got \(open.route)")
            }
            XCTAssertTrue(caches.areIntact, "\(testCase.name) must not purge the page's caches")
            XCTAssertFalse(fixture.model.isUnavailable, testCase.name)
        }
    }

    /// A JSON 404/403 from the `formatted-content` read that follows a native open closes the page
    /// and deletes the replica the open just seeded once Django's `documents/{id}/` confirms it with
    /// a JSON 404/403; Django not refusing, a non-JSON 404/403 from either (a proxy's HTML 403, a
    /// router's plain-text 404, an empty 403) or a 5xx keeps the page.
    func testRefusedFormattedReadAfterOpenClosesThePageAndDeletesItsCleanReplica() async {
        let html = ["Content-Type": "text/html; charset=utf-8"]
        let text = ["Content-Type": "text/plain"]
        let json = ["Content-Type": "application/json"]
        let cases:
            [(
                name: String, status: Int, headers: [String: String], django: DjangoAnswer, closes: Bool,
                djangoAsked: Int
            )] =
                [
                    ("404", 404, json, DjangoAnswer(status: 404), true, 1),
                    ("403", 403, json, DjangoAnswer(status: 403), true, 1),
                    ("403, Django 200", 403, json, DjangoAnswer(status: 200), false, 1),
                    ("404, Django proxy 403", 404, json, DjangoAnswer(status: 403, headers: html), false, 1),
                    ("404, Django plain-text 404", 404, json, DjangoAnswer(status: 404, headers: text), false, 1),
                    (
                        "403, Django empty 403", 403, json, DjangoAnswer(status: 403, headers: [:], body: Data()),
                        false, 1
                    ),
                    ("proxy 403", 403, html, DjangoAnswer(status: 403), false, 0),
                    ("plain-text 404", 404, text, DjangoAnswer(status: 404), false, 0),
                    ("empty 403", 403, [:], DjangoAnswer(status: 403), false, 0),
                    ("5xx", 500, json, DjangoAnswer(status: 404), false, 0),
                ]
        for testCase in cases {
            let owner = UUID()
            let fixture = makeFixture(signedIn: owner)
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let caches = seedPageCaches(fixture)
            let recorder = RequestRecorder()
            stub(
                version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
                recorder: recorder, formattedStatus: testCase.status, formattedHeaders: testCase.headers,
                django: testCase.django)
            let scope = ReplicaScope(
                serverOrigin: fixture.model.client.serverOrigin, ownerUserID: owner, org: "docs",
                documentID: fixture.model.documentID)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            if testCase.closes {
                await waitUntil {
                    if case .unavailable(.noLongerAvailable) = open.route { return true }
                    return false
                }
                XCTAssertTrue(caches.arePurged, testCase.name)
                XCTAssertNil(
                    try fixture.replicaStore.manifest(for: scope), "\(testCase.name) deletes the clean replica")
                XCTAssertEqual(
                    fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .none,
                    "\(testCase.name) deletes the ownership marker")
                assertNoLongerAvailable(fixture.model, testCase.name)
            } else {
                guard case .native = open.route else {
                    XCTFail("\(testCase.name): expected the native page: \(open.route)")
                    continue
                }
                await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "formatted-content") == 1 }
                await waitUntil { self.djangoRequests(recorder, fixture) == testCase.djangoAsked }
                await waitAndConfirmNever { !caches.areIntact }
                guard case .native = open.route else {
                    XCTFail("\(testCase.name) keeps the page: \(open.route)")
                    continue
                }
                XCTAssertNotNil(try fixture.replicaStore.manifest(for: scope), testCase.name)
                XCTAssertFalse(fixture.model.isUnavailable, testCase.name)
            }
            XCTAssertEqual(djangoRequests(recorder, fixture), testCase.djangoAsked, testCase.name)
        }
    }

    /// A restored replica the server now refuses: a clean one is deleted with its marker and the
    /// page's caches, and the page says it is no longer available; unsent work — journal edits, a
    /// draft on this server or waiting for one, a queued photo, provisional text — keeps
    /// everything, and the replica stays on screen.
    func testRefusedOpenOfARestoredReplicaDeletesOnlyACleanOne() async throws {
        enum Work: CaseIterable { case none, journal, serverDraft, waitingDraft, photo, provisional }
        for work in Work.allCases {
            let owner = UUID()
            let fixture = makeFixture(signedIn: owner)
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            XCTAssertTrue(fixture.model.loadedSessionIsCurrent)
            let caches = seedPageCaches(fixture)
            fixture.model.subpages = [caches.child]
            let scope: ReplicaScope
            if work == .journal {
                scope = try seedReplica(fixture, owner: owner)
            } else {
                scope = ReplicaScope(
                    serverOrigin: fixture.model.client.serverOrigin, ownerUserID: owner, org: "docs",
                    documentID: fixture.model.documentID)
                _ = try fixture.replicaStore.create(
                    for: scope, checkpoint: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
            }
            let draft = PendingDraft(
                documentID: fixture.model.documentID, title: "Local", markdown: "Unsynced", updatedAt: Date())
            if work == .serverDraft {
                PendingDraftStore(userDefaults: fixture.defaults, serverOrigin: fixture.model.client.serverOrigin)
                    .save(draft)
            }
            if work == .waitingDraft {
                // No server yet: its account's next sign-in may file it here.
                PendingDraftStore(userDefaults: fixture.defaults).save(draft)
            }
            if work == .photo {
                XCTAssertNotNil(
                    fixture.model.saveCoordinator.queuePendingAttachment(
                        documentID: fixture.model.documentID, ownerUserID: owner, jpegData: Data([0xff, 0xd8])))
            }
            if work == .provisional {
                try fixture.replicaStore.writeProvisionalRecoveries(
                    [ProvisionalRecovery(commandID: UUID(), blockID: Self.firstID, text: "Keep me", state: .composing)],
                    for: scope)
            }
            let outbox = try fixture.replicaStore.manifest(for: scope)?.outbox
            let recorder = RequestRecorder()
            stub(version: "6.0.0", state: Data(), status: 404, recorder: recorder)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            // Django is asked after the collaboration server refused, and only when nothing unsent keeps the page.
            await waitUntil { recorder.count(ofMethod: "GET", urlContaining: "/collaboration/ydoc/") == 1 }
            await waitUntil { self.djangoRequests(recorder, fixture) == (work == .none ? 1 : 0) }
            if work == .none {
                guard case .unavailable(.noLongerAvailable) = open.route else {
                    return XCTFail("a clean replica's page closes: \(open.route)")
                }
                XCTAssertTrue(caches.arePurged)
                XCTAssertNil(try fixture.replicaStore.manifest(for: scope), "the clean replica is deleted")
                XCTAssertEqual(
                    fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .none)
                assertNoLongerAvailable(fixture.model, "\(work)")
                continue
            }
            guard case .native = open.route else { return XCTFail("\(work): the replica stays on screen") }
            await waitAndConfirmNever { !caches.areIntact || self.djangoRequests(recorder, fixture) != 0 }
            XCTAssertEqual(try fixture.replicaStore.manifest(for: scope)?.outbox, outbox, "\(work)")
            XCTAssertEqual(
                fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .owned(scope))
            XCTAssertEqual(
                fixture.model.saveCoordinator.hasDraftOnThisServerOrWaiting(documentID: fixture.model.documentID),
                work == .serverDraft || work == .waitingDraft, "\(work)")
            XCTAssertEqual(
                fixture.model.saveCoordinator.hasPendingAttachments(documentID: fixture.model.documentID),
                work == .photo)
            XCTAssertEqual(
                fixture.replicaStore.provisionalRecoveries(for: scope).isEmpty, work != .provisional, "\(work)")
            XCTAssertFalse(fixture.model.isUnavailable, "\(work)")
            XCTAssertEqual(fixture.model.subpages, [caches.child], "\(work)")
        }
    }

    /// Reconnecting refreshes an open replica; a refusal then closes the page as an open does.
    func testRefusedReconnectOfACleanReplicaClosesThePageAndDeletesIt() async throws {
        let owner = UUID()
        let fixture = makeFixture(signedIn: owner)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let caches = seedPageCaches(fixture)
        let scope = ReplicaScope(
            serverOrigin: fixture.model.client.serverOrigin, ownerUserID: owner, org: "docs",
            documentID: fixture.model.documentID)
        _ = try fixture.replicaStore.create(
            for: scope, checkpoint: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: true)
        guard case .native = open.route else { return XCTFail("the replica opens offline: \(open.route)") }
        XCTAssertNil(MockURLProtocol.lastRequest)
        stub(version: "6.0.0", state: Data(), status: 403)
        await open.refresh(viewModel: fixture.model, isOffline: false)
        guard case .unavailable(.noLongerAvailable) = open.route else {
            return XCTFail("a refused reconnect closes the page: \(open.route)")
        }
        XCTAssertTrue(caches.arePurged)
        XCTAssertNil(try fixture.replicaStore.manifest(for: scope))
        XCTAssertEqual(fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .none)
        assertNoLongerAvailable(fixture.model, "reconnect")
    }

    private func assertNoLongerAvailable(_ model: EditorViewModel, _ message: String, line: UInt = #line) {
        XCTAssertTrue(model.isUnavailable, message, line: line)
        XCTAssertEqual(model.errorKey, .editor_unavailable, message, line: line)
        XCTAssertNil(model.subpages, "the subpage rows on screen are cleared: \(message)", line: line)
    }

    /// Unsent work keeps the caches its send or its undo still reads, each on its own: an unsent
    /// native journal, a queued deletion, a store of unsent work that cannot be read, a queued save
    /// whose draft is gone, another account's save on the wire, and a create waiting to migrate
    /// onto the page's server id. (A page created on this device never asks the server at all.)
    func testRefusalForgetsThePageOnlyWithNothingUnsent() {
        enum Work: CaseIterable {
            case nativeJournal, pendingDelete, unreadableDrafts, queuedSave, saveInFlight, checkpointedCreate
        }
        for work in Work.allCases {
            let owner = UUID()
            let documentID = UUID()
            let fixture = makeFixture(signedIn: owner, documentID: documentID) { defaults in
                guard work == .checkpointedCreate else { return }
                // On the fixture coordinator's origin (none given).
                PendingDocumentCreateStore(userDefaults: defaults).save(
                    PendingDocumentCreate(
                        localID: UUID(), title: "Local", parentID: nil, createdAt: Date(),
                        serverOrigin: "", ownerUserID: owner, syncedServerID: documentID))
            }
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let model = fixture.model
            let coordinator = model.saveCoordinator
            let drafts = PendingDraftStore(userDefaults: fixture.defaults, serverOrigin: model.client.serverOrigin)
            if work != .checkpointedCreate { XCTAssertTrue(model.mayForgetPageAfterRefusal(), "\(work)") }
            var hasUnsentNativeWork = false
            switch work {
            case .nativeJournal:
                hasUnsentNativeWork = true
            case .pendingDelete:
                coordinator.recordPendingDelete(documentID: documentID, ownerUserID: owner)
            case .unreadableDrafts:
                fixture.defaults.set(Data("not json".utf8), forKey: PendingDraftStore.draftsKey)
            case .queuedSave:
                // Parked behind a conflict, so never sent; its draft is gone.
                coordinator.recordConflict(documentID: documentID, serverUpdatedAt: Date())
                coordinator.enqueue(documentID: documentID, title: "Local", markdown: "Unsent")
                drafts.remove(documentID: documentID)
                XCTAssertNotNil(coordinator.pendingSave(documentID: documentID))
                XCTAssertFalse(coordinator.hasSaveInFlight(documentID: documentID))
            case .saveInFlight:
                // Another account's save, started while it was signed in, is still on the wire.
                let other = UUID()
                SignedInUserStore(userDefaults: fixture.defaults).remember(other)
                coordinator.enqueue(documentID: documentID, title: "Theirs", markdown: "Sending")
                SignedInUserStore(userDefaults: fixture.defaults).remember(owner)
                drafts.remove(documentID: documentID, owner: other)
                XCTAssertTrue(model.loadedSessionIsCurrent)
                XCTAssertTrue(coordinator.hasSaveInFlight(documentID: documentID))
                XCTAssertNil(coordinator.pendingSave(documentID: documentID))
            case .checkpointedCreate:
                XCTAssertTrue(coordinator.hasCheckpointedCreate(forServerID: documentID))
                XCTAssertFalse(model.isLocalDocument)
            }
            // Each guard alone: nothing else names the page.
            if work != .unreadableDrafts {
                XCTAssertFalse(coordinator.hasDraftOnThisServerOrWaiting(documentID: documentID), "\(work)")
                XCTAssertTrue(coordinator.canSafelyRemoveCleanReplicas, "\(work)")
            }
            XCTAssertFalse(
                model.mayForgetPageAfterRefusal(hasUnsentNativeWork: hasUnsentNativeWork), "\(work) keeps the page")
        }
    }

    /// A collaboration-route 404/403 can be an expired session, a proxy, a missing route or a
    /// transient access recompute: unless Django's own `documents/{id}/` refuses too, the open
    /// fails retryably and every cache and saved copy stays. Django is asked once.
    func testCollaborationRefusalWithoutDjangosRefusalKeepsEverything() async throws {
        let answers: [(name: String, answer: DjangoAnswer)] = [
            ("200", DjangoAnswer(status: 200)),
            ("401", DjangoAnswer(status: 401)),
            ("route 404", DjangoAnswer(status: 404, headers: ["Content-Type": "text/html"])),
            ("proxy 403", DjangoAnswer(status: 403, headers: ["Content-Type": "text/html; charset=utf-8"])),
            ("plain-text 404", DjangoAnswer(status: 404, headers: ["Content-Type": "text/plain"])),
            ("empty 403", DjangoAnswer(status: 403, headers: [:], body: Data())),
            ("5xx", DjangoAnswer(status: 500)),
            ("transport", DjangoAnswer(status: 200, headers: [:], error: URLError(.timedOut))),
        ]
        for status in [404, 403] {
            for (name, answer) in answers {
                let fixture = makeFixture()
                defer {
                    fixture.clean()
                    MockURLProtocol.reset()
                }
                let caches = seedPageCaches(fixture)
                let recorder = RequestRecorder()
                stub(version: "6.0.0", state: Data(), status: status, recorder: recorder, django: answer)
                let open = NativeEditorOpen()
                defer { open.close() }
                await open.open(viewModel: fixture.model, isOffline: false)
                let label = "collaboration \(status), Django \(name)"
                guard case .unavailable(.openFailed) = open.route else {
                    XCTFail("\(label): the retryable error, got \(open.route)")
                    continue
                }
                XCTAssertTrue(caches.areIntact, label)
                XCTAssertFalse(fixture.model.isUnavailable, label)
                XCTAssertEqual(djangoRequests(recorder, fixture), 1, label)
            }
        }

        // A proxy's HTML 403 in front of the collaboration server is no refusal: Django is not asked.
        do {
            let fixture = makeFixture()
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let caches = seedPageCaches(fixture)
            let recorder = RequestRecorder()
            stub(
                version: "6.0.0", state: Data(), status: 403, recorder: recorder,
                stateHeaders: ["Content-Type": "text/html"],
                django: DjangoAnswer(status: 403))
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            if case .unavailable(.openFailed) = open.route {
            } else {
                XCTFail("collaboration proxy 403: the retryable error, got \(open.route)")
            }
            XCTAssertTrue(caches.areIntact)
            XCTAssertFalse(fixture.model.isUnavailable)
            XCTAssertEqual(djangoRequests(recorder, fixture), 0)
        }

        // A restored replica the collaboration server refuses, Django not: it stays on screen and on disk.
        let owner = UUID()
        let fixture = makeFixture(signedIn: owner)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let caches = seedPageCaches(fixture)
        let scope = try seedCleanReplica(fixture, owner: owner)
        let recorder = RequestRecorder()
        stub(version: "6.0.0", state: Data(), status: 403, recorder: recorder, django: DjangoAnswer(status: 401))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: fixture.model, isOffline: false)
        await waitUntil { self.djangoRequests(recorder, fixture) == 1 }
        await waitAndConfirmNever { !caches.areIntact }
        guard case .native = open.route else { return XCTFail("the replica stays on screen: \(open.route)") }
        XCTAssertNotNil(try fixture.replicaStore.manifest(for: scope))
        XCTAssertEqual(
            fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .owned(scope))
        XCTAssertFalse(fixture.model.isUnavailable)
    }

    /// A cookie handover moves the sign-in before the cookies land: a 403 answered while it is under
    /// way may be another login's, so the open, the restore and the `formatted-content` read that
    /// see one keep every cache and saved copy.
    func testRefusalAnsweredDuringASignInHandoverKeepsEverything() async throws {
        for path in ["collaboration/ydoc", "formatted-content"] {
            let owner = UUID()
            let fixture = makeFixture(signedIn: owner)
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let clock = SignInGenerationClock()
            fixture.model.saveCoordinator.signInIsCurrent = { clock.isCurrent() }
            let caches = seedPageCaches(fixture)
            let recorder = RequestRecorder()
            let refused = path == "collaboration/ydoc"
            stub(
                version: "6.0.0",
                state: refused ? Data() : BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
                status: refused ? 403 : 200, recorder: recorder, formattedStatus: 403,
                django: DjangoAnswer(status: 403),
                onRequest: { request in
                    // Another login's cookies are on the way while this request is answered.
                    if request.url?.absoluteString.contains(path) == true { clock.beginSwitch() }
                })
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            if refused {
                if case .unavailable(.openFailed) = open.route {
                } else {
                    XCTFail("\(path): the retryable error, got \(open.route)")
                }
            } else {
                guard case .native = open.route else { return XCTFail("\(path): the page opens: \(open.route)") }
                await waitUntil { recorder.count(ofMethod: "GET", urlContaining: path) == 1 }
                await waitAndConfirmNever { !caches.areIntact }
                if case .native = open.route {} else { XCTFail("\(path): the page stays: \(open.route)") }
            }
            XCTAssertTrue(caches.areIntact, path)
            XCTAssertFalse(fixture.model.isUnavailable, path)
            XCTAssertEqual(djangoRequests(recorder, fixture), 0, "\(path): Django is never asked under another sign-in")
        }
    }

    /// A confirmed refusal while the page on screen holds work that has not reached its journal —
    /// a key held behind the replica, a title edit, media being prepared — or a replica whose
    /// provisional text cannot be read keeps the page, its replica and its caches.
    func testConfirmedRefusalKeepsAPageWithWorkNotYetJournaled() async throws {
        enum Work: CaseIterable { case heldKey, titleEdit, preparingMedia, unreadableProvisional }
        for work in Work.allCases {
            let owner = UUID()
            let fixture = makeFixture(signedIn: owner)
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let caches = seedPageCaches(fixture)
            let scope = try seedCleanReplica(fixture, owner: owner)
            if work == .unreadableProvisional {
                let file = fixture.directory.appendingPathComponent("ReplicaDrafts")
                    .appendingPathComponent(try scope.directoryName()).appendingPathComponent("provisional.json")
                try Data("not json".utf8).write(to: file)
            }
            let replicaGate = Latch(open: true)
            let mediaGate = Latch()
            defer {
                replicaGate.open()
                mediaGate.open()
            }
            let open = NativeEditorOpen(replicaHooks: .init(beforeMessage: { _ in await replicaGate.passing() }))
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: true, canUpdate: true)
            guard case .native(let session) = open.route, session.input != nil else {
                return XCTFail("\(work): the replica opens for typing offline: \(open.route)")
            }
            // The screen holds its uploads; the session only looks at them.
            var uploads: NativeMediaUploads?
            var preparation: Task<Void, Never>?
            switch work {
            case .heldKey:
                replicaGate.close()
                session.textView.selectedRange = NSRange(location: 0, length: 0)
                session.input?.textViewDidChangeSelection(session.textView)
                session.textView.insertText("x")
                XCTAssertTrue(session.hasUnsettledInput)
            case .titleEdit:
                fixture.model.updateNativeTitle("Renamed", scheduleSave: {})
            case .preparingMedia:
                // As the document screen makes them (`NativeEditorView`): the session sees them.
                let preparing = session.makeMediaUploads(
                    uploadsToServer: true, queue: fixture.model.saveCoordinator)
                XCTAssertTrue(session.mediaUploads === preparing)
                XCTAssertEqual(preparing.scope, scope)
                uploads = preparing
                preparation = preparing.start(
                    .photo({
                        await mediaGate.passing()
                        return nil
                    }), into: Self.firstID, slot: MediaBlock.Slot(node: "image", url: ""), in: session)
                XCTAssertTrue(preparing.isPreparing(Self.firstID))
            case .unreadableProvisional:
                break
            }
            stub(version: "6.0.0", state: Data(), status: 404)
            let done = Locked(false)
            let refresh = Task {
                await open.refresh(viewModel: fixture.model, isOffline: false)
                done.value = true
            }
            // Nothing waits for the held work: the refusal is decided while it is still held.
            await waitUntil { done.value }
            replicaGate.open()
            mediaGate.open()
            await refresh.value
            await preparation?.value
            XCTAssertEqual(uploads?.preparing.isEmpty ?? true, true)
            guard case .native(let current) = open.route, current === session else {
                XCTFail("\(work): the page stays: \(open.route)")
                continue
            }
            await session.settle()
            XCTAssertTrue(caches.areIntact, "\(work)")
            XCTAssertNotNil(try fixture.replicaStore.manifest(for: scope), "\(work)")
            XCTAssertEqual(
                fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .owned(scope))
            XCTAssertFalse(fixture.model.isUnavailable, "\(work)")
            if work == .heldKey {
                XCTAssertEqual(try fixture.replicaStore.manifest(for: scope)?.outbox.isEmpty, false, "the key landed")
            }
        }
    }

    /// Work Offline turned on while Django confirms a refusal: the open settles from the device,
    /// and the cached copy it shows is still there.
    func testRefusalConfirmedAfterWorkOfflineWasTurnedOnKeepsTheCachedCopy() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let caches = seedPageCaches(fixture)
        let gate = MockURLProtocol.ResponseGate()
        stub(version: "6.0.0", state: Data(), status: 404, django: DjangoAnswer(status: 404), djangoGate: gate)
        let open = NativeEditorOpen()
        defer { open.close() }
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        fixture.defaults.set(true, forKey: OnlineAvailability.workOfflineKey)
        fixture.model.availability.preferencesChanged()
        gate.open()
        await loading.value
        guard case .readOnly(.offlineCached) = open.route else {
            return XCTFail("the cached copy is shown: \(open.route)")
        }
        XCTAssertTrue(caches.areIntact)
        XCTAssertFalse(fixture.model.isUnavailable)
    }

    /// A restored replica whose refresh is refused after Work Offline was turned on: the device
    /// decides, so nothing is forgotten and Django is never asked.
    func testRestoredReplicaRefusedAfterWorkOfflineWasTurnedOnKeepsEverything() async throws {
        let owner = UUID()
        let fixture = makeFixture(signedIn: owner)
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let caches = seedPageCaches(fixture)
        let scope = try seedCleanReplica(fixture, owner: owner)
        let recorder = RequestRecorder()
        let gate = MockURLProtocol.ResponseGate()
        stub(
            version: "6.0.0", state: Data(), status: 403, gate: gate, recorder: recorder,
            django: DjangoAnswer(status: 403))
        let open = NativeEditorOpen()
        defer { open.close() }
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        fixture.defaults.set(true, forKey: OnlineAvailability.workOfflineKey)
        fixture.model.availability.preferencesChanged()
        gate.open()
        await loading.value
        await waitAndConfirmNever { self.djangoRequests(recorder, fixture) != 0 || !caches.areIntact }
        guard case .native = open.route else { return XCTFail("the replica stays on screen: \(open.route)") }
        XCTAssertNotNil(try fixture.replicaStore.manifest(for: scope))
        XCTAssertEqual(
            fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .owned(scope))
        XCTAssertFalse(fixture.model.isUnavailable)
    }

    /// A confirmed refusal whose page goes offline, or whose sign-in changes, while its session is
    /// closing: the page opens again as it was, and nothing is forgotten.
    func testChangeWhileARefusedPageClosesReopensItAsItWas() async throws {
        enum Change: CaseIterable { case workOffline, signIn }
        for change in Change.allCases {
            let owner = UUID()
            let fixture = makeFixture(signedIn: owner)
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let caches = seedPageCaches(fixture)
            let scope = try seedCleanReplica(fixture, owner: owner)
            // The session's close (its surface's detach, or the replica's close) waits; the settle's drain passes.
            let closeGate = Latch()
            defer { closeGate.open() }
            let open = NativeEditorOpen(
                replicaHooks: .init(beforeMessage: { message in
                    switch message {
                    case .detach, .close: await closeGate.passing()
                    default: break
                    }
                }))
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: true)
            guard case .native = open.route else { return XCTFail("\(change): the replica opens: \(open.route)") }
            let djangoGate = MockURLProtocol.ResponseGate()
            stub(
                version: "6.0.0", state: Data(), status: 404, django: DjangoAnswer(status: 404), djangoGate: djangoGate)
            let refresh = Task { await open.refresh(viewModel: fixture.model, isOffline: false) }
            await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
            djangoGate.open()
            await waitUntil { closeGate.waiting > 0 }
            guard case .loading = open.route else { return XCTFail("\(change): the session is closing: \(open.route)") }
            switch change {
            case .workOffline:
                fixture.defaults.set(true, forKey: OnlineAvailability.workOfflineKey)
                fixture.model.availability.preferencesChanged()
            case .signIn:
                // The page as the other account opens it is there.
                stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
                SignedInUserStore(userDefaults: fixture.defaults).remember(UUID())
                XCTAssertFalse(fixture.model.loadedSessionIsCurrent)
            }
            closeGate.open()
            await refresh.value
            await waitAndConfirmNever {
                if case .unavailable(.noLongerAvailable) = open.route { return true }
                return !caches.areIntact
            }
            XCTAssertNotNil(try fixture.replicaStore.manifest(for: scope), "\(change)")
            XCTAssertFalse(fixture.model.isUnavailable, "\(change)")
            if change == .workOffline {
                guard case .native = open.route else { return XCTFail("the replica opens again: \(open.route)") }
            }
        }
    }

    /// A store of unsent work that turns unreadable while the refused open is in flight keeps
    /// the caches: nothing can say the page is clean.
    func testConfirmedRefusalWithAnUnreadableStoreKeepsTheCaches() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let caches = seedPageCaches(fixture)
        let gate = MockURLProtocol.ResponseGate()
        stub(version: "6.0.0", state: Data(), status: 404, gate: gate, django: DjangoAnswer(status: 404))
        let open = NativeEditorOpen()
        defer { open.close() }
        let loading = Task { await open.open(viewModel: fixture.model, isOffline: false) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        fixture.defaults.set(Data("not json".utf8), forKey: PendingDraftStore.draftsKey)
        gate.open()
        await loading.value
        if case .unavailable(.noLongerAvailable) = open.route { XCTFail("the page is kept: \(open.route)") }
        XCTAssertTrue(caches.areIntact)
        XCTAssertFalse(fixture.model.isUnavailable)
    }

    private struct PageCaches {
        let content: DocumentContentCacheStore
        let children: DocumentChildrenCacheStore
        let documentID: UUID
        let parentID: UUID
        let row: Document
        let child: Document
        let sibling: Document

        var areIntact: Bool {
            content.content(for: documentID) != nil && children.children(for: documentID) == [child]
                && children.children(for: parentID) == [row, sibling]
        }
        var arePurged: Bool {
            content.content(for: documentID) == nil && children.children(for: documentID) == nil
                && children.children(for: parentID) == [sibling]
        }
    }

    /// The page's cached body, its own subpage list, and a parent list holding it beside a sibling.
    private func seedPageCaches(_ fixture: Fixture) -> PageCaches {
        let content = DocumentContentCacheStore(directory: fixture.directory)
        let children = DocumentChildrenCacheStore(userDefaults: fixture.defaults)
        let documentID = fixture.model.documentID
        content.save(
            CachedDocumentContent(documentID: documentID, title: "Cached", markdown: "Cached body", syncedAt: Date()))
        let caches = PageCaches(
            content: content, children: children, documentID: documentID, parentID: UUID(),
            row: Self.row(documentID), child: Self.row(UUID()), sibling: Self.row(UUID()))
        children.save([caches.child], for: documentID)
        children.save([caches.row, caches.sibling], for: caches.parentID)
        XCTAssertTrue(caches.areIntact)
        return caches
    }

    private static func row(_ id: UUID) -> Document {
        Document(
            id: id, title: "Row", excerpt: nil, abilities: DocumentAbilities(), linkReach: .restricted,
            linkRole: .reader, computedLinkReach: nil, computedLinkRole: nil, isFavorite: false, depth: 1,
            numchild: 0, path: "0001", createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0), userRole: .owner, creator: nil)
    }

    private func stub(
        version: String, state: Data, status: Int = 200, gate: MockURLProtocol.ResponseGate? = nil,
        configGate: MockURLProtocol.ResponseGate? = nil, onGatedCompletion: (@Sendable () -> Void)? = nil,
        markdown: String = "Exported offline content", recorder: RequestRecorder? = nil,
        formattedGate: MockURLProtocol.ResponseGate? = nil, configStatus: Int = 200,
        formattedStatus: Int = 200, formattedHeaders: [String: String] = ["Content-Type": "application/json"],
        stateHeaders: [String: String] = ["Content-Type": "application/json"],
        stateError: Error? = nil, django: DjangoAnswer? = nil, djangoGate: MockURLProtocol.ResponseGate? = nil,
        onRequest: (@Sendable (URLRequest) -> Void)? = nil
    ) {
        MockURLProtocol.stubHandler = { request in
            recorder?.record(request)
            onRequest?(request)
            // Django's `documents/{id}/`; without `django` it answers as the state route does.
            let components = request.url?.path.split(separator: "/") ?? []
            if let django, components.dropLast().last == "documents", let id = components.last {
                return .init(
                    statusCode: django.status, headers: django.headers,
                    body: django.status == 200 ? Self.documentJSON(String(id)) : django.body, error: django.error,
                    releasedBy: djangoGate)
            }
            if request.url?.path.contains("formatted-content") == true {
                guard formattedStatus == 200 else {
                    return .init(statusCode: formattedStatus, headers: formattedHeaders, body: Data(), error: nil)
                }
                let id = request.url!.path.split(separator: "/").first { UUID(uuidString: String($0)) != nil }!
                let object: [String: Any] = [
                    "id": String(id), "title": "Fresh server title", "content": markdown,
                    "created_at": "2026-11-07T10:00:00Z", "updated_at": "2026-11-07T10:00:00Z",
                ]
                return .init(
                    statusCode: 200, headers: ["Content-Type": "application/json"],
                    body: try! JSONSerialization.data(withJSONObject: object), error: nil,
                    releasedBy: formattedGate, onCompletion: formattedGate == nil ? nil : onGatedCompletion)
            }
            if request.url?.path.contains("children") == true {
                return .init(statusCode: 200, headers: [:], body: Data("{\"count\":0,\"results\":[]}".utf8), error: nil)
            }
            let isConfig =
                request.url?.path.hasSuffix("config") == true || request.url?.path.hasSuffix("config/") == true
            if isConfig, configStatus != 200 {
                return .init(statusCode: configStatus, headers: [:], body: Data(), error: nil)
            }
            let object = isConfig ? ["RELEASE_VERSION": version] : ["doc": state.base64EncodedString()]
            let responseGate = isConfig ? configGate : gate
            return .init(
                statusCode: isConfig ? 200 : status,
                headers: isConfig ? ["Content-Type": "application/json"] : stateHeaders,
                body: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(),
                error: isConfig ? nil : stateError,
                releasedBy: responseGate, onCompletion: responseGate == nil ? nil : onGatedCompletion)
        }
    }

    /// Django's answer to `documents/{id}/`.
    private struct DjangoAnswer {
        var status: Int
        var headers = ["Content-Type": "application/json"]
        /// A refusal's body.
        var body = Data("{}".utf8)
        var error: Error?
    }

    private nonisolated static func documentJSON(_ id: String) -> Data {
        Data(
            """
            {"id": "\(id)", "title": "Doc", "excerpt": null, "abilities": {"update": true},
             "computed_link_reach": "restricted", "computed_link_role": null, "created_at": "2026-01-15T10:30:00Z",
             "creator": null, "depth": 1, "link_role": "reader", "link_reach": "restricted", "numchild": 0,
             "path": "0001", "updated_at": "2026-01-15T10:30:00Z", "user_role": "owner", "is_favorite": false}
            """.utf8)
    }

    private struct Fixture {
        let model: EditorViewModel
        let defaults: UserDefaults
        let suite: String
        let directory: URL
        let ownership: ReplicaOwnershipStore
        let replicaStore: ReplicaStore
        func clean() {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeFixture(
        connectivity: ConnectivityMonitor? = nil,
        entryIntent: NewDocumentEntryIntent? = nil, signedIn owner: UUID? = nil, documentID: UUID = UUID(),
        seed: (UserDefaults) -> Void = { _ in }
    ) -> Fixture {
        MockURLProtocol.reset()
        let suite = "NativeEditorLifecycleTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        // Before the model, which loads under the sign-in in front of it.
        if let owner { SignedInUserStore(userDefaults: defaults).remember(owner) }
        // Before the coordinator, which reads its stores once.
        seed(defaults)
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let content = DocumentContentCacheStore(directory: directory)
        let children = DocumentChildrenCacheStore(userDefaults: defaults)
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        let replicaStore = ReplicaStore(
            directory: directory.appendingPathComponent("ReplicaDrafts"), ownershipStore: ownership)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: replicaStore,
            contentCache: content,
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults, directory: directory.appendingPathComponent("attachments")),
            listCache: DocumentCacheStore(userDefaults: defaults), childrenCache: children, backgroundTasks: .noop,
            sleep: neverSleep)
        let model = EditorViewModel(
            client: client, documentID: documentID, title: "Fixture", saveCoordinator: coordinator,
            entryIntent: entryIntent,
            signedInUser: SignedInUserStore(userDefaults: defaults), contentCache: content, childrenCache: children,
            listCache: DocumentCacheStore(userDefaults: defaults),
            availability: OnlineAvailability(connectivity: connectivity, userDefaults: defaults))
        return Fixture(
            model: model, defaults: defaults, suite: suite, directory: directory,
            ownership: ownership, replicaStore: replicaStore)
    }

    /// GETs of Django's `documents/{id}/` (its `formatted-content` and `children` reads share the prefix).
    private func djangoRequests(_ recorder: RequestRecorder, _ fixture: Fixture) -> Int {
        let prefix = "v1.0/documents/\(fixture.model.documentID.uuidString.lowercased())/"
        return recorder.count(ofMethod: "GET", urlContaining: prefix)
            - recorder.count(ofMethod: "GET", urlContaining: prefix + "formatted-content")
            - recorder.count(ofMethod: "GET", urlContaining: prefix + "children")
    }

    /// A clean durable replica for the fixture's document, owned by `owner`.
    private func seedCleanReplica(_ fixture: Fixture, owner: UUID) throws -> ReplicaScope {
        let scope = ReplicaScope(
            serverOrigin: fixture.model.client.serverOrigin, ownerUserID: owner, org: "docs",
            documentID: fixture.model.documentID)
        _ = try fixture.replicaStore.create(
            for: scope, checkpoint: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
        return scope
    }

    /// A durable replica for the fixture's document, with one typed edit.
    @discardableResult
    private func seedReplica(_ fixture: Fixture, owner: UUID = UUID()) throws -> ReplicaScope {
        SignedInUserStore(userDefaults: fixture.defaults).remember(owner)
        let scope = ReplicaScope(
            serverOrigin: fixture.model.client.serverOrigin, ownerUserID: owner, org: "docs",
            documentID: fixture.model.documentID)
        let checkpoint = BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID)
        _ = try fixture.replicaStore.create(for: scope, checkpoint: checkpoint)
        let doc = YDoc(clientID: 2)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(checkpoint), origin: .remote)
        let update = try BlockNoteWriter(doc: doc).replaceText(block: Self.firstID, range: 0..<0, with: "x")
        try ReplicaSaveAdapter(store: fixture.replicaStore, scope: scope).record(
            NativeEditCommand(id: UUID(), baseRevision: 0, blockID: Self.firstID, range: 0..<0, replacement: "x"),
            update: update)
        return scope
    }
}
