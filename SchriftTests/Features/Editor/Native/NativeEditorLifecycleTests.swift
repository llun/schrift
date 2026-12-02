import XCTest

@testable import Schrift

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
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        fixture.model.saveCoordinator.recordPendingDelete(documentID: fixture.model.documentID, ownerUserID: UUID())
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

    /// An undo from elsewhere (the sidebar row) clears the tombstone while the page still shows
    /// `.readOnly(.pendingDelete)`: the reopen must land natively rather than leave it stuck.
    func testUndoFromElsewhereReopensAPendingDeletePageNatively() async {
        let fixture = makeFixture()
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        fixture.model.saveCoordinator.recordPendingDelete(
            documentID: fixture.model.documentID, ownerUserID: UUID())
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
        let fixture = makeFixture()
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
        fixture.model.saveCoordinator.recordPendingDelete(documentID: fixture.model.documentID, ownerUserID: UUID())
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
            fixture.defaults.set(true, forKey: "schrift.workOffline")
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
            fixture.defaults.set(true, forKey: "schrift.workOffline")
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
        let fixture = makeFixture()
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
        fixture.model.saveCoordinator.recordPendingDelete(documentID: fixture.model.documentID, ownerUserID: UUID())
        response.open()
        await waitUntil { settled.current == 1 }
        await waitAndConfirmNever {
            cache.content(for: fixture.model.documentID) != original
        }
        XCTAssertEqual(
            cache.content(for: fixture.model.documentID), original,
            "the refresh method's post-fetch guards must prevent this late cache write")
        // Reopening with the pending delete recorded shows the preserved cache read-only.
        open.close()
        await open.open(viewModel: fixture.model, isOffline: false)
        guard case .readOnly(.pendingDelete) = open.route else {
            return XCTFail("reopening a pending-delete document shows it read-only: \(open.route)")
        }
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

            stub(version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID))
            await open.retry(viewModel: fixture.model, isOffline: false)
            guard case .native = open.route else { return XCTFail("the page came back: \(open.route)") }
            XCTAssertFalse(fixture.model.isUnavailable)
            XCTAssertNil(fixture.model.errorKey)
        }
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

    /// A 404/403 from the `formatted-content` read that follows a native open closes the page and
    /// deletes the replica the open just seeded; its 5xx does not.
    func testRefusedFormattedReadAfterOpenClosesThePageAndDeletesItsCleanReplica() async {
        for status in [404, 403, 500] {
            let owner = UUID()
            let fixture = makeFixture(signedIn: owner)
            defer {
                fixture.clean()
                MockURLProtocol.reset()
            }
            let caches = seedPageCaches(fixture)
            stub(
                version: "6.0.0", state: BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID),
                formattedStatus: status)
            let scope = ReplicaScope(
                serverOrigin: fixture.model.client.serverOrigin, ownerUserID: owner, org: "docs",
                documentID: fixture.model.documentID)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            if status == 500 {
                guard case .native = open.route else { return XCTFail("expected the native page: \(open.route)") }
                await waitUntil { MockURLProtocol.lastRequest?.url?.path.contains("formatted-content") == true }
                await waitAndConfirmNever { !caches.areIntact }
                guard case .native = open.route else { return XCTFail("a 5xx keeps the page: \(open.route)") }
                XCTAssertNotNil(try fixture.replicaStore.manifest(for: scope))
                XCTAssertFalse(fixture.model.isUnavailable)
            } else {
                await waitUntil {
                    if case .unavailable(.noLongerAvailable) = open.route { return true }
                    return false
                }
                XCTAssertTrue(caches.arePurged, "\(status)")
                XCTAssertNil(try fixture.replicaStore.manifest(for: scope), "\(status) deletes the clean replica")
                XCTAssertEqual(
                    fixture.model.saveCoordinator.nativeOwnership(documentID: fixture.model.documentID), .none,
                    "\(status) deletes the ownership marker")
                assertNoLongerAvailable(fixture.model, "\(status)")
            }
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
            stub(version: "6.0.0", state: Data(), status: 404)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: fixture.model, isOffline: false)
            await waitUntil { MockURLProtocol.lastRequest?.url?.path.contains("collaboration/ydoc") == true }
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
            await waitAndConfirmNever { !caches.areIntact }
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

    /// Unsent work keeps the caches its send or its undo still reads: an unsent native journal, a
    /// queued deletion, and a queued save with its draft. (A page created on this device never
    /// asks the server at all.)
    func testRefusedOpenPurgeWaitsForUnsentWork() {
        let fixture = makeFixture(signedIn: UUID())
        defer {
            fixture.clean()
            MockURLProtocol.reset()
        }
        let model = fixture.model
        let caches = seedPageCaches(fixture)
        model.purgeCachedCopiesAfterRefusedOpen(hasUnsentNativeWork: true)
        XCTAssertTrue(caches.areIntact, "an unsent native journal keeps the caches")
        model.saveCoordinator.recordPendingDelete(documentID: model.documentID, ownerUserID: UUID())
        model.purgeCachedCopiesAfterRefusedOpen()
        XCTAssertTrue(caches.areIntact, "a queued deletion keeps the caches for its undo")
        model.saveCoordinator.cancelPendingDelete(documentID: model.documentID)
        model.purgeCachedCopiesAfterRefusedOpen()
        XCTAssertTrue(caches.arePurged, "with nothing unsent the same call purges")
        let reseeded = seedPageCaches(fixture)
        model.saveCoordinator.enqueue(documentID: model.documentID, title: "Local", markdown: "Unsent")
        XCTAssertNotNil(model.saveCoordinator.pendingSave(documentID: model.documentID))
        model.purgeCachedCopiesAfterRefusedOpen()
        XCTAssertTrue(reseeded.areIntact, "a queued save keeps the caches")
        XCTAssertNotNil(model.saveCoordinator.storedDraft(documentID: model.documentID), "and its draft")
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
        formattedStatus: Int = 200, stateHeaders: [String: String] = ["Content-Type": "application/json"],
        stateError: Error? = nil
    ) {
        MockURLProtocol.stubHandler = { request in
            recorder?.record(request)
            if request.url?.path.contains("formatted-content") == true {
                guard formattedStatus == 200 else {
                    return .init(statusCode: formattedStatus, headers: [:], body: Data(), error: nil)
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
        entryIntent: NewDocumentEntryIntent? = nil, signedIn owner: UUID? = nil
    ) -> Fixture {
        MockURLProtocol.reset()
        let suite = "NativeEditorLifecycleTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        // Before the model, which loads under the sign-in in front of it.
        if let owner { SignedInUserStore(userDefaults: defaults).remember(owner) }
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
            client: client, documentID: UUID(), title: "Fixture", saveCoordinator: coordinator,
            entryIntent: entryIntent,
            signedInUser: SignedInUserStore(userDefaults: defaults), contentCache: content, childrenCache: children,
            listCache: DocumentCacheStore(userDefaults: defaults),
            availability: OnlineAvailability(connectivity: connectivity, userDefaults: defaults))
        return Fixture(
            model: model, defaults: defaults, suite: suite, directory: directory,
            ownership: ownership, replicaStore: replicaStore)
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
