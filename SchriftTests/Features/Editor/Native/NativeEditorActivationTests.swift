import SwiftUI
import XCTest

@testable import Schrift
@testable import SchriftCore

/// Slice B: the production open route types into a durable replica behind the
/// default-off switch, saves through the coordinator and refuses stale accounts.
@MainActor
final class NativeEditorActivationTests: DocumentEngineTestCase {
    private let owner = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

    // MARK: - Open

    func testSwitchOnSeedsAReplicaWritesTheMarkerAndEnablesTyping() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
        XCTAssertNotNil(session.input, "an eligible document must be typeable")
        let scope = ReplicaScope(
            serverOrigin: env.model.client.serverOrigin, ownerUserID: owner, org: "docs",
            documentID: env.model.documentID)
        XCTAssertEqual(session.scope, scope)
        XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .owned(scope))
        XCTAssertEqual(try env.replicaStore.manifest(for: scope)?.revision, 0)
        XCTAssertNil(open.editUnavailableReason)
    }

    /// Another account's waiting classic edits for this document: seeding would write an
    /// ownership marker that leaves that account's draft unsyncable, so the document opens
    /// read-only and nothing is seeded.
    func testAnotherAccountsClassicDraftKeepsTheDocumentUnseeded() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        ServerStub(owner: owner, state: seedState()).install()
        PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://docs.example.org").save(
            PendingDraft(
                documentID: env.model.documentID, title: "Theirs", markdown: "Unsynced elsewhere",
                updatedAt: Date(), ownerUserID: UUID()))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)

        guard case .native(let session) = open.route else { return XCTFail("expected a read-only native session") }
        XCTAssertNil(session.input)
        XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .none)
        XCTAssertEqual(open.editUnavailableReason, .anotherAccountsEdits)
    }

    /// The native editor is always on: an eligible Docs 6 document opens on the native route.
    func testEligibleDocs6DocumentRoutesToNative() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        ServerStub(owner: owner, state: seedState()).install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native = open.route else { return XCTFail("a fresh install must open the native route") }
    }

    /// A stored answer that proves Docs 6 decides what the open asks it (the route and the org):
    /// the document request goes out while `/config/` is still in flight, and the refresh lands
    /// beside it.
    func testStoredDocs6ConfigAsksForTheDocumentWithoutWaitingForConfig() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        let configGate = MockURLProtocol.ResponseGate()
        server.configGate = configGate
        server.install()
        ServerConfigStore(userDefaults: env.defaults).remember(
            ServerConfig(releaseVersion: "6.0.0"), forServerOrigin: env.model.client.serverOrigin)

        let open = NativeEditorOpen()
        defer { open.close() }
        let opening = Task { await open.open(viewModel: env.model, isOffline: false, canUpdate: true) }
        await waitUntil { server.log.count(ofMethod: "GET", urlContaining: "/collaboration/ydoc/") == 1 }
        XCTAssertEqual(
            server.log.count(ofMethod: "GET", urlContaining: "/collaboration/ydoc/"), 1,
            "stored settings that prove Docs 6 must not hold the document request behind /config/")
        configGate.open()
        await opening.value
        guard case .native = open.route else { return XCTFail("expected a native session") }
        XCTAssertEqual(
            server.log.count(ofMethod: "GET", urlContaining: "/config/"), 1,
            "the stored answer is still refreshed beside the open")
    }

    /// A stored org the server has since moved from answers an empty page: the open waits for the
    /// refreshed answer and asks the server's own org instead of opening that empty page.
    func testStoredOrgTheServerMovedFromOpensTheDocumentFromTheRefreshedOrg() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.collaborationWsUrl = "wss://docs.example.org/collaboration/ws/v1/moved"
        server.stateOrg = "moved"
        server.install()
        ServerConfigStore(userDefaults: env.defaults).remember(
            ServerConfig(releaseVersion: "6.0.0"), forServerOrigin: env.model.client.serverOrigin)

        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
        XCTAssertEqual(server.log.count(ofMethod: "GET", urlContaining: "/ydoc/v1/docs/"), 1)
        XCTAssertEqual(server.log.count(ofMethod: "GET", urlContaining: "/ydoc/v1/moved/"), 1)
        XCTAssertFalse(text(session, block: 0).isEmpty, "the page opens with the document, not the empty room")
    }

    /// A page the moved org no longer holds is refused through the same Django confirmation as a
    /// first answer: the re-asked state is not a bare request.
    func testAMovedOrgThatRefusesThePageGoesThroughTheRefusalPath() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.collaborationWsUrl = "wss://docs.example.org/collaboration/ws/v1/moved"
        server.stateOrg = "moved"
        server.install()
        ServerConfigStore(userDefaults: env.defaults).remember(
            ServerConfig(releaseVersion: "6.0.0"), forServerOrigin: env.model.client.serverOrigin)
        let open = NativeEditorOpen()
        defer { open.close() }
        server.refusingOrg = "moved"
        server.detailStatus = 404
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        XCTAssertEqual(server.log.count(ofMethod: "GET", urlContaining: "/ydoc/v1/moved/"), 1)
        guard case .unavailable(.noLongerAvailable) = open.route else {
            return XCTFail("a refusal Django confirms closes the page, not a failed open: \(open.route)")
        }
    }

    /// With nothing stored the open still waits for `/config/`: the document request follows that
    /// answer, and the answer is stored for the next open.
    func testOpenWithNothingStoredAsksForConfigBeforeTheDocument() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native = open.route else { return XCTFail("expected a native session") }
        let config = try XCTUnwrap(server.log.indexOfFirstRequest(method: "GET", urlContaining: "/config/"))
        let state = try XCTUnwrap(
            server.log.indexOfFirstRequest(method: "GET", urlContaining: "/collaboration/ydoc/"))
        XCTAssertLessThan(config, state, "unknown settings are asked for before the document")
        XCTAssertNotNil(
            ServerConfigStore(userDefaults: env.defaults).config(forServerOrigin: env.model.client.serverOrigin),
            "the answer is stored for the next open")
    }

    /// A first open builds one native surface: the state is projected once, for typability, and
    /// the text view on screen is the seeded replica's own.
    func testFirstOpenBuildsOneNativeSurface() async throws {
        NativeEditorDiagnosticsStore.shared.reset()
        NativeEditorDiagnosticsStore.shared.setForcedCollection(true)
        defer {
            NativeEditorDiagnosticsStore.shared.setForcedCollection(nil)
            NativeEditorDiagnosticsStore.shared.reset()
        }
        let env = makeEnvironment()
        defer { env.clean() }
        ServerStub(owner: owner, state: seedState()).install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
        XCTAssertNotNil(session.input, "the seeded surface is the typeable one")
        XCTAssertEqual(
            NativeEditorDiagnosticsStore.shared.snapshot().sessions.count, 1,
            "a first open builds the native text view once")
    }

    func testFirstOpenRecordsStepTimingsOnlyWhenCollectingAndNotOnOwnedReopen() async throws {
        let firstOpenStages: [NativeEditorStage] = [
            .openServerConfig, .openDocumentState, .openOfflineCacheRefresh,
        ]
        NativeEditorDiagnosticsStore.shared.reset()
        defer {
            NativeEditorDiagnosticsStore.shared.setForcedCollection(nil)
            NativeEditorDiagnosticsStore.shared.reset()
        }

        // 1. First open (seeded writable path) with collection enabled: exactly one sample per stage under sessionSeq.
        NativeEditorDiagnosticsStore.shared.setForcedCollection(true)
        let state = seedState()
        let env = makeEnvironment()
        defer { env.clean() }
        ServerStub(owner: owner, state: state).install()

        let firstOpen = NativeEditorOpen()
        await firstOpen.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let firstSession) = firstOpen.route else {
            return XCTFail("expected a seeded native session on first open")
        }
        XCTAssertNotNil(firstSession.scope)
        XCTAssertGreaterThan(firstSession.sessionSeq, 0)
        await waitUntil {
            NativeEditorDiagnosticsStore.shared
                .sessionSummary(for: firstSession.sessionSeq)?
                .stages[NativeEditorStage.openOfflineCacheRefresh.rawValue]?.count == 1
        }
        let firstSummary = try XCTUnwrap(
            NativeEditorDiagnosticsStore.shared.sessionSummary(for: firstSession.sessionSeq))
        for stage in firstOpenStages {
            let distribution = try XCTUnwrap(
                firstSummary.stages[stage.rawValue], "missing \(stage.rawValue) on first open")
            XCTAssertEqual(distribution.count, 1, "expected exactly one \(stage.rawValue) sample")
            XCTAssertGreaterThanOrEqual(distribution.maxMs, 0)
        }
        let firstSnapshot = NativeEditorDiagnosticsStore.shared.snapshot()
        let firstStageSamples = firstSnapshot.recentSamples.filter { firstOpenStages.contains($0.stage) }
        XCTAssertEqual(firstStageSamples.count, firstOpenStages.count)
        XCTAssertTrue(
            firstStageSamples.allSatisfy { $0.sessionSeq == firstSession.sessionSeq },
            "all first-open step timings must be attributed to the active session")
        let stateSample = try XCTUnwrap(firstStageSamples.first { $0.stage == .openDocumentState })
        XCTAssertEqual(stateSample.byteCount, state.count)

        // 2. Reopen (owned replica) with collection still enabled: none of the three first-open stages are recorded.
        firstOpen.close()
        let reopen = NativeEditorOpen()
        defer { reopen.close() }
        await reopen.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let reopenedSession) = reopen.route else {
            return XCTFail("expected an owned native session on reopen")
        }
        XCTAssertNotEqual(reopenedSession.sessionSeq, firstSession.sessionSeq)
        let reopenSummary = try XCTUnwrap(
            NativeEditorDiagnosticsStore.shared.sessionSummary(for: reopenedSession.sessionSeq))
        for stage in firstOpenStages {
            XCTAssertNil(
                reopenSummary.stages[stage.rawValue], "reopen must not record \(stage.rawValue)")
        }
        let reopenSamples = NativeEditorDiagnosticsStore.shared.snapshot().recentSamples.filter {
            $0.sessionSeq == reopenedSession.sessionSeq && firstOpenStages.contains($0.stage)
        }
        XCTAssertTrue(reopenSamples.isEmpty)

        // 3. First open (inspect-only path for another account's draft) with collection enabled: records all three under sessionSeq.
        NativeEditorDiagnosticsStore.shared.reset()
        let inspectEnv = makeEnvironment()
        defer { inspectEnv.clean() }
        PendingDraftStore(userDefaults: inspectEnv.defaults, serverOrigin: "https://docs.example.org").save(
            PendingDraft(
                documentID: inspectEnv.model.documentID, title: "Theirs", markdown: "Unsynced elsewhere",
                updatedAt: Date(), ownerUserID: UUID()))
        ServerStub(owner: owner, state: state).install()
        let inspectOpen = NativeEditorOpen()
        defer { inspectOpen.close() }
        await inspectOpen.open(viewModel: inspectEnv.model, isOffline: false, canUpdate: true)
        guard case .native(let inspectSession) = inspectOpen.route else {
            return XCTFail("expected an inspect-only native session for another account's draft")
        }
        XCTAssertNil(inspectSession.scope)
        XCTAssertGreaterThan(inspectSession.sessionSeq, 0)
        await waitUntil {
            NativeEditorDiagnosticsStore.shared
                .sessionSummary(for: inspectSession.sessionSeq)?
                .stages[NativeEditorStage.openOfflineCacheRefresh.rawValue]?.count == 1
        }
        let inspectSummary = try XCTUnwrap(
            NativeEditorDiagnosticsStore.shared.sessionSummary(for: inspectSession.sessionSeq))
        for stage in firstOpenStages {
            let distribution = try XCTUnwrap(
                inspectSummary.stages[stage.rawValue], "missing \(stage.rawValue) on inspect-only first open")
            XCTAssertEqual(distribution.count, 1)
        }

        // 4. First open with collection disabled: none of the stages are recorded.
        NativeEditorDiagnosticsStore.shared.reset()
        NativeEditorDiagnosticsStore.shared.setForcedCollection(false)
        let offEnv = makeEnvironment()
        defer { offEnv.clean() }
        ServerStub(owner: owner, state: state).install()
        let offOpen = NativeEditorOpen()
        defer { offOpen.close() }
        await offOpen.open(viewModel: offEnv.model, isOffline: false, canUpdate: true)
        guard case .native(let offSession) = offOpen.route else {
            return XCTFail("expected a native session when collection is disabled")
        }
        XCTAssertEqual(offSession.sessionSeq, 0)
        await waitUntil { offEnv.model.contentCache.content(for: offEnv.documentID) != nil }
        let offSnapshot = NativeEditorDiagnosticsStore.shared.snapshot()
        XCTAssertEqual(offSnapshot.totalSampleCount, 0)
        XCTAssertTrue(offSnapshot.sessions.isEmpty)
        for stage in firstOpenStages {
            XCTAssertNil(offSnapshot.stageDistributions[stage.rawValue])
        }
    }

    func testFirstOpenShowsNativeWithoutWaitingForOfflineCacheRefresh() async throws {
        NativeEditorDiagnosticsStore.shared.reset()
        defer {
            NativeEditorDiagnosticsStore.shared.setForcedCollection(nil)
            NativeEditorDiagnosticsStore.shared.reset()
        }
        NativeEditorDiagnosticsStore.shared.setForcedCollection(true)

        // 1. First open reaches `.native` while formatted-content is still held on a gate,
        //    then updates the classic cache and records `openOfflineCacheRefresh` once released.
        let state = seedState()
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: state)
        server.serverTitle = "Fresh server title"
        server.serverContent = "Fresh server-exported offline text"
        let gate = MockURLProtocol.ResponseGate()
        server.contentGate = gate
        server.install()

        let open = NativeEditorOpen()
        defer {
            gate.open()
            open.close()
        }
        let openTask = Task { await open.open(viewModel: env.model, isOffline: false, canUpdate: true) }
        await waitUntil(timeout: 2) {
            if case .native = open.route { return true }
            return false
        }
        guard case .native(let session) = open.route else {
            return XCTFail("first open must reach .native before formatted-content completes")
        }
        await openTask.value
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && server.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }
        XCTAssertNotNil(session.scope)
        XCTAssertNotNil(session.input)
        XCTAssertEqual(env.model.title, "Fresh server title")
        XCTAssertNotNil(env.model.lastSyncedAt)
        XCTAssertNil(
            env.model.contentCache.content(for: env.documentID),
            "classic cache must still be empty while formatted-content is pending")
        let pendingSummary = try XCTUnwrap(
            NativeEditorDiagnosticsStore.shared.sessionSummary(for: session.sessionSeq))
        XCTAssertEqual(pendingSummary.stages[NativeEditorStage.openServerConfig.rawValue]?.count, 1)
        XCTAssertEqual(pendingSummary.stages[NativeEditorStage.openDocumentState.rawValue]?.count, 1)
        XCTAssertNil(
            pendingSummary.stages[NativeEditorStage.openOfflineCacheRefresh.rawValue],
            "openOfflineCacheRefresh must not be recorded before the background refresh finishes")

        gate.open()
        await waitUntil {
            env.model.contentCache.content(for: env.documentID)?.markdown == "Fresh server-exported offline text"
        }
        XCTAssertGreaterThanOrEqual(
            env.model.saveCoordinator.contentCacheWrites, 1,
            "the body an open caches is what the watch's next send follows")
        await waitUntil {
            NativeEditorDiagnosticsStore.shared
                .sessionSummary(for: session.sessionSeq)?
                .stages[NativeEditorStage.openOfflineCacheRefresh.rawValue]?.count == 1
        }
        let cached = try XCTUnwrap(env.model.contentCache.content(for: env.documentID))
        XCTAssertEqual(cached.title, "Fresh server title")
        let refreshSamples = NativeEditorDiagnosticsStore.shared.snapshot().recentSamples.filter {
            $0.stage == .openOfflineCacheRefresh
        }
        XCTAssertEqual(refreshSamples.count, 1)
        XCTAssertEqual(refreshSamples.first?.sessionSeq, session.sessionSeq)
        open.close()

        // 2. Closing while the deferred refresh is in flight cancels it and never writes the cache or records a stage.
        NativeEditorDiagnosticsStore.shared.reset()
        let closedEnv = makeEnvironment()
        defer { closedEnv.clean() }
        let closedServer = ServerStub(owner: owner, state: state)
        closedServer.serverContent = "Closed-open body that must not cache"
        let closedGate = MockURLProtocol.ResponseGate()
        let closedSettled = Counter()
        closedServer.contentGate = closedGate
        closedServer.onContentCompletion = { _ = closedSettled.next() }
        closedServer.install()

        let closedOpen = NativeEditorOpen()
        defer {
            closedGate.open()
            closedOpen.close()
        }
        await closedOpen.open(viewModel: closedEnv.model, isOffline: false, canUpdate: true)
        guard case .native(let closedSession) = closedOpen.route else {
            return XCTFail("expected .native before formatted-content completes")
        }
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && closedServer.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }
        closedOpen.close()
        closedGate.open()
        await waitUntil { closedSettled.current == 1 }
        await waitAndConfirmNever {
            closedEnv.model.contentCache.content(for: closedEnv.documentID) != nil
                || NativeEditorDiagnosticsStore.shared
                    .sessionSummary(for: closedSession.sessionSeq)?
                    .stages[NativeEditorStage.openOfflineCacheRefresh.rawValue] != nil
        }

        // 3. Superseding via reopen cancels the previous refresh so its late response never writes the cache.
        NativeEditorDiagnosticsStore.shared.reset()
        let supersededEnv = makeEnvironment()
        defer { supersededEnv.clean() }
        let supersededServer = ServerStub(owner: owner, state: state)
        supersededServer.serverContent = "Superseded body that must not cache"
        let supersededGate = MockURLProtocol.ResponseGate()
        let supersededSettled = Counter()
        supersededServer.contentGate = supersededGate
        supersededServer.onContentCompletion = { _ = supersededSettled.next() }
        supersededServer.install()

        let supersededOpen = NativeEditorOpen()
        defer {
            supersededGate.open()
            supersededOpen.close()
        }
        await supersededOpen.open(viewModel: supersededEnv.model, isOffline: false, canUpdate: true)
        guard case .native(let supersededSession) = supersededOpen.route else {
            return XCTFail("expected .native before formatted-content completes")
        }
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && supersededServer.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }
        supersededOpen.reopen(viewModel: supersededEnv.model, isOffline: true, canUpdate: true)
        await waitUntil {
            if case .native(let reopened) = supersededOpen.route {
                return reopened.sessionSeq != supersededSession.sessionSeq
            }
            return false
        }
        supersededGate.open()
        await waitUntil { supersededSettled.current == 1 }
        await waitAndConfirmNever {
            supersededEnv.model.contentCache.content(for: supersededEnv.documentID) != nil
                || NativeEditorDiagnosticsStore.shared
                    .sessionSummary(for: supersededSession.sessionSeq)?
                    .stages[NativeEditorStage.openOfflineCacheRefresh.rawValue] != nil
        }
    }

    func testLateFirstOpenRefreshDoesNotAdvanceBaselineOrClobberTitleWhenNativeEditsPending() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.serverUpdatedAt = "2026-11-07T10:00:00Z"
        // Simulate a concurrent web edit arriving before formatted-content answers.
        server.formattedTitle = "Web Edit Title"
        server.formattedUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverContent = "Web edit body"
        let gate = MockURLProtocol.ResponseGate()
        let settled = Counter()
        server.contentGate = gate
        server.onContentCompletion = { _ = settled.next() }
        server.install()

        let open = NativeEditorOpen()
        defer {
            gate.open()
            open.close()
        }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else {
            return XCTFail("expected .native before formatted-content completes")
        }
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && server.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }
        XCTAssertEqual(env.model.title, "Base Title")
        let syncedBefore = try XCTUnwrap(env.model.lastSyncedAt)

        // User types body text inside the 10 s debounce window (journaled, not yet handed to coordinator).
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        XCTAssertTrue(session.hasPendingSave)
        XCTAssertNil(env.model.saveCoordinator.pendingSave(documentID: env.documentID))
        XCTAssertNil(env.model.saveCoordinator.storedDraft(documentID: env.documentID))

        // Late formatted-content lands with the newer web edit.
        gate.open()
        await waitUntil { settled.current == 1 }
        await waitUntil {
            env.model.contentCache.content(for: env.documentID)?.markdown == "Web edit body"
        }
        XCTAssertEqual(env.model.title, "Base Title", "late refresh must not replace title while native edits pending")
        XCTAssertEqual(
            env.model.lastSyncedAt, syncedBefore,
            "late refresh must not advance lastSyncedAt while native edits pending")

        // Flush offline and replay against the newer server: baseline was not advanced, so the web edit is noticed.
        server.isOffline = true
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }

        server.serverTitle = "Web Edit Title"
        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.contentGate = nil
        server.isOffline = false
        await env.model.saveCoordinator.syncPendingDrafts()
        XCTAssertNil(env.model.syncConflict)
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.documentID)) }
        XCTAssertEqual(server.patchedUpdates.count, 1)
        XCTAssertTrue(
            env.model.saveCoordinator.hasMergedNotice(documentID: env.documentID),
            "baseline must stay at the open timestamp so replay notices the concurrent web edit")
        XCTAssertFalse(server.titles.contains("Base Title"), "the web's rename is not reverted")
    }

    func testDeferredRefreshSkipsCacheWriteWhileSaveIsInFlight() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverContent = "Pre-save body that must not be cached"
        let contentGate = MockURLProtocol.ResponseGate()
        let patchGate = MockURLProtocol.ResponseGate()
        let contentSettled = Counter()
        server.contentGate = contentGate
        server.patchGate = patchGate
        server.onContentCompletion = { _ = contentSettled.next() }
        server.install()

        let open = NativeEditorOpen()
        defer {
            contentGate.open()
            patchGate.open()
            open.close()
        }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else {
            return XCTFail("expected .native before formatted-content completes")
        }
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && server.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }

        // Start a save that stays in flight on patchGate while formatted-content is still pending.
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("In-flight ")
        await session.settle()
        open.flushPendingSave()
        await waitUntil {
            env.model.saveCoordinator.hasSaveInFlight(documentID: env.documentID)
                && server.log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/") == 1
        }

        // Release formatted-content while the save is still in flight: cache write must be skipped.
        contentGate.open()
        await waitUntil { contentSettled.current == 1 }
        await waitAndConfirmNever {
            env.model.contentCache.content(for: env.documentID) != nil
        }

        patchGate.open()
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.documentID)) }
    }

    func testIntegrateServerStateCancelsInFlightFirstOpenRefresh() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Initial Title"
        server.serverContent = "Stale first-open body"
        let firstGate = MockURLProtocol.ResponseGate()
        let firstSettled = Counter()
        server.contentGate = firstGate
        server.onContentCompletion = { _ = firstSettled.next() }
        server.install()

        let open = NativeEditorOpen()
        defer {
            firstGate.open()
            open.close()
        }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native = open.route else {
            return XCTFail("expected .native before formatted-content completes")
        }
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && server.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }

        // Newer reconnect refresh runs via integrateServerState with newer content and no gate.
        server.contentGate = nil
        server.onContentCompletion = nil
        server.serverTitle = "Newer Reconnect Title"
        server.serverContent = "Newer reconnect body"
        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        await open.refresh(viewModel: env.model, isOffline: false)
        XCTAssertEqual(env.model.contentCache.content(for: env.documentID)?.markdown, "Newer reconnect body")
        XCTAssertEqual(env.model.title, "Newer Reconnect Title")

        // Release the older first-open refresh: it must have been cancelled and never overwrite the newer cache/title.
        firstGate.open()
        await waitUntil { firstSettled.current == 1 }
        await waitAndConfirmNever {
            env.model.contentCache.content(for: env.documentID)?.markdown != "Newer reconnect body"
                || env.model.title != "Newer Reconnect Title"
        }
    }

    func testLateRefreshDoesNotReplaceTitleWhileTitleFieldIsFocused() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.serverUpdatedAt = "2026-11-07T10:00:00Z"
        server.formattedTitle = "Web Renamed Title"
        server.formattedUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverContent = "Updated body"
        let gate = MockURLProtocol.ResponseGate()
        let settled = Counter()
        server.contentGate = gate
        server.onContentCompletion = { _ = settled.next() }
        server.install()

        let open = NativeEditorOpen()
        defer {
            gate.open()
            open.close()
        }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native = open.route else {
            return XCTFail("expected .native before formatted-content completes")
        }
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && server.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }
        XCTAssertEqual(env.model.title, "Base Title")

        // User focuses the title field before typing (hasPendingNativeTitleEdit is still false).
        env.model.isTitleFocused = true
        gate.open()
        await waitUntil { settled.current == 1 }
        await waitUntil { env.model.contentCache.content(for: env.documentID)?.markdown == "Updated body" }
        XCTAssertEqual(
            env.model.title, "Base Title",
            "late refresh must not replace the on-screen title while the title field is focused")
    }

    func testApplyNativeOpenMetadataPreservesCachedBaselineAndRefreshNeverRegressesTimestamp() throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let nov6 = ISO8601DateFormatter().date(from: "2026-11-06T10:00:00Z")!
        let nov7 = ISO8601DateFormatter().date(from: "2026-11-07T10:00:00Z")!
        let nov8 = ISO8601DateFormatter().date(from: "2026-11-08T10:00:00Z")!

        // 1. Existing cached baseline: applyNativeOpenMetadata keeps the cached body and advances nothing.
        env.model.contentCache.save(
            CachedDocumentContent(
                documentID: env.documentID, title: "Cached Title", markdown: "# Cached Body",
                syncedAt: nov7, serverUpdatedAt: nov7))
        env.model.seedNativeMetadataIfNeeded()
        env.model.applyNativeOpenMetadata(serverTitle: "Fresh Title", serverUpdatedAt: nov8)
        let afterOpen = try XCTUnwrap(
            env.model.nativeEnqueueInputs(cached: nil, draft: nil, fallbackTitle: "Fallback").baseline)
        XCTAssertEqual(afterOpen.markdown, "# Cached Body", "cached baseline body must be preserved")
        XCTAssertEqual(afterOpen.serverUpdatedAt, nov7, "cached baseline timestamp must not be advanced")
        XCTAssertNil(afterOpen.markdownIsLocal)
        XCTAssertNil(afterOpen.bodyIsUnknown)

        // 2. Newer refresh advances baseline to Nov 8; an older Nov 6 response must never regress it.
        env.model.applyNativeServerContent(
            formatted: FormattedDocumentContent(
                id: env.documentID, title: "Nov 8 Title", content: "# Nov 8 Body",
                createdAt: nov6, updatedAt: nov8),
            leafNesting: .unknown)
        env.model.applyNativeServerContent(
            formatted: FormattedDocumentContent(
                id: env.documentID, title: "Stale Nov 6 Title", content: "# Stale Body",
                createdAt: nov6, updatedAt: nov6),
            leafNesting: .unknown)
        let afterStale = try XCTUnwrap(
            env.model.nativeEnqueueInputs(cached: nil, draft: nil, fallbackTitle: "Fallback").baseline)
        XCTAssertEqual(afterStale.serverUpdatedAt, nov8, "baseline timestamp must never regress to an older fetch")
        XCTAssertEqual(afterStale.markdown, "# Nov 8 Body")
    }

    func testUnchangedDeferredRefreshFillsSeededBaselineBodyWhileEditsPendingSoLaterWebRenameMerges() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let nov7 = ISO8601DateFormatter().date(from: "2026-11-07T10:00:00Z")!
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.serverUpdatedAt = "2026-11-07T10:00:00Z"
        server.serverContent = "First paragraph."
        let gate = MockURLProtocol.ResponseGate()
        let settled = Counter()
        server.contentGate = gate
        server.onContentCompletion = { _ = settled.next() }
        server.install()

        let open = NativeEditorOpen()
        defer {
            gate.open()
            open.close()
        }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else {
            return XCTFail("expected .native before formatted-content completes")
        }
        await waitUntil {
            MockURLProtocol.deferredDeliveryCount == 1
                && server.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1
        }
        let syncedBefore = try XCTUnwrap(env.model.lastSyncedAt)

        // User types body text while the deferred refresh is still pending.
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        XCTAssertTrue(session.hasPendingSave)

        // Deferred refresh returns with the exact same Nov 7 timestamp (provably the ancestor).
        gate.open()
        await waitUntil { settled.current == 1 }
        await waitUntil { env.model.contentCache.content(for: env.documentID)?.markdown == "First paragraph." }
        XCTAssertEqual(
            env.model.lastSyncedAt, syncedBefore,
            "lastSyncedAt must still respect the unsaved-work guard")
        XCTAssertEqual(env.model.title, "Base Title")

        let upgraded = try XCTUnwrap(
            env.model.nativeEnqueueInputs(cached: nil, draft: nil, fallbackTitle: "Fallback").baseline)
        XCTAssertEqual(
            upgraded.markdown, "First paragraph.",
            "an unchanged deferred refresh must fill the seeded timestamp-only baseline body")
        XCTAssertEqual(upgraded.serverUpdatedAt, nov7)
        XCTAssertNil(upgraded.bodyIsUnknown)

        // Flush offline, then a co-author renames only the title at a newer timestamp on the server.
        server.isOffline = true
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }

        server.serverTitle = "Web Renamed Title"
        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverContent = "First paragraph."
        server.contentGate = nil
        server.onContentCompletion = nil
        server.isOffline = false
        await env.model.saveCoordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.documentID)) }

        // Body matches the filled-in ancestor baseline, and a body-only save sends no title PATCH.
        XCTAssertNil(env.model.syncConflict, "a web title-only rename must not raise a body conflict")
        XCTAssertEqual(server.patchedUpdates.count, 1)
        XCTAssertTrue(server.titles.isEmpty, "a body-only native save must not send a title PATCH")
        XCTAssertEqual(env.model.saveCoordinator.knownServerTitle(documentID: env.documentID), "Web Renamed Title")
        XCTAssertEqual(env.model.contentCache.content(for: env.documentID)?.title, "Web Renamed Title")
    }

    /// A page created on this device before the switch was on is still a classic draft. Opening
    /// it offline must convert it and land on the native route, not the classic editor.
    func testAClassicUnsentPageWithTheSwitchOnRoutesToNativeOffline() async throws {
        let env = makeEnvironment(serverOrigin: "https://docs.example.org")
        defer { env.clean() }
        let origin = env.model.client.serverOrigin
        env.creates.save(
            PendingDocumentCreate(
                localID: env.documentID, title: "Local", parentID: nil, createdAt: Date(),
                serverOrigin: origin, ownerUserID: owner))
        env.drafts.save(
            PendingDraft(documentID: env.documentID, title: "Local", markdown: "# Notes", updatedAt: Date()))
        ServerConfigStore(userDefaults: env.defaults).remember(
            ServerConfig(releaseVersion: "6.0.0"), forServerOrigin: origin)
        let model = env.relaunch()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: model, isOffline: true, canUpdate: true)

        guard case .native(let session) = open.route else { return XCTFail("expected the native route") }
        let scope = try XCTUnwrap(session.scope)
        XCTAssertEqual(scope.documentID, env.documentID)
        XCTAssertEqual(model.saveCoordinator.nativeOwnership(documentID: env.documentID), .owned(scope))
        XCTAssertNil(MockURLProtocol.lastRequest, "an offline open must not touch the network")
    }

    /// A classic local create still becomes a native replica on open.
    func testAClassicUnsentPageConvertsOnOpen() async throws {
        let env = makeEnvironment(serverOrigin: "https://docs.example.org")
        defer { env.clean() }
        let origin = env.model.client.serverOrigin
        env.creates.save(
            PendingDocumentCreate(
                localID: env.documentID, title: "Local", parentID: nil, createdAt: Date(),
                serverOrigin: origin, ownerUserID: owner))
        env.drafts.save(
            PendingDraft(documentID: env.documentID, title: "Local", markdown: "# Notes", updatedAt: Date()))
        ServerConfigStore(userDefaults: env.defaults).remember(
            ServerConfig(releaseVersion: "6.0.0"), forServerOrigin: origin)
        let model = env.relaunch()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }

        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: model, isOffline: true, canUpdate: true)

        guard case .native(let session) = open.route else { return XCTFail("expected the native route") }
        let scope = try XCTUnwrap(session.scope)
        XCTAssertEqual(scope.documentID, env.documentID)
        XCTAssertEqual(model.saveCoordinator.nativeOwnership(documentID: env.documentID), .owned(scope))
        XCTAssertNil(MockURLProtocol.lastRequest, "an offline open must not touch the network")
    }

    /// Another screen on the same page may be a classic editor mid-edit, so the open must not
    /// convert under it: the page stays classic and unowned.
    func testAClassicUnsentPageOpenOnAnotherScreenIsNotConvertedOnOpen() async throws {
        let env = makeEnvironment(serverOrigin: "https://docs.example.org")
        defer { env.clean() }
        let origin = env.model.client.serverOrigin
        env.creates.save(
            PendingDocumentCreate(
                localID: env.documentID, title: "Local", parentID: nil, createdAt: Date(),
                serverOrigin: origin, ownerUserID: owner))
        env.drafts.save(
            PendingDraft(documentID: env.documentID, title: "Local", markdown: "# Notes", updatedAt: Date()))
        ServerConfigStore(userDefaults: env.defaults).remember(
            ServerConfig(releaseVersion: "6.0.0"), forServerOrigin: origin)
        let model = env.relaunch()
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
        }
        model.saveCoordinator.retainOpenEditor(documentID: env.documentID)
        model.noteEditorAppeared()
        XCTAssertEqual(model.saveCoordinator.openEditorCount(documentID: env.documentID), 2)

        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: model, isOffline: true, canUpdate: true)

        XCTAssertEqual(model.saveCoordinator.nativeOwnership(documentID: env.documentID), ReplicaOwnership.none)
        XCTAssertNil(env.drafts.draft(for: env.documentID)?.replica)
    }

    /// PR08b: the restore runs on the replica session, off the main actor. An
    /// open closed meanwhile drops (and closes) what it restored: the route
    /// never shows a session for a gone open.
    func testAnOpenClosedDuringTheRestoreDropsTheRestoredSession() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        _ = try seedReplica(env, typed: "x")
        let attach = Latch()
        let open = NativeEditorOpen(
            replicaHooks: DocumentReplicaSession.Hooks(onReplicaWork: { attach.pass() }))
        let opening = Task { await open.open(viewModel: env.model, isOffline: true, canUpdate: true) }
        await waitUntil { attach.waiting == 1 }
        open.close()
        attach.open()
        await opening.value
        guard case .loading = open.route else { return XCTFail("a closed open shows nothing") }
        XCTAssertNil(open.editUnavailableReason)
    }

    func testOwnedReplicaRestoresOfflineFirstThenIntegratesTheServerState() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        let peer = try makeDoc(clientID: 7)
        defer { peer.destroy() }
        _ = try BlockNoteWriter(doc: peer).replaceText(block: Self.thirdID, range: 0..<0, with: "server ")
        let server = ServerStub(owner: owner, state: try YStateEncoder.encodeStateAsUpdate(peer))
        let gate = MockURLProtocol.ResponseGate()
        server.stateGate = gate
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        let opening = Task { await open.open(viewModel: env.model, isOffline: false, canUpdate: true) }
        await waitUntil { server.log.count(ofMethod: "GET", urlContaining: "/collaboration/ydoc/") == 1 }
        // Before the server answers, the durable replica is already on screen and typeable.
        guard case .native(let session) = open.route else { return XCTFail("restore must not wait for the server") }
        XCTAssertNotNil(session.input)
        XCTAssertTrue(text(session, block: 0).hasPrefix("x"))
        gate.open()
        await opening.value
        XCTAssertTrue(text(session, block: 0).hasPrefix("x"), "the local edit survives integration")
        XCTAssertTrue(text(session, block: 2).hasPrefix("server "))
        let manifest = try XCTUnwrap(env.replicaStore.manifest(for: scope))
        XCTAssertEqual(manifest.revision, 2, "the server state is journaled into the same owner")
        XCTAssertEqual(manifest.outbox, [1], "a remote integration never enters the local outbox")
    }

    func testRichDocumentAndReaderGetReadOnlyDurableReplicaAndRestoreOffline() async throws {
        for (rich, canUpdate) in [(true, true), (false, false)] {
            let env = makeEnvironment()
            defer { env.clean() }
            var blocks = Self.seedBlocks()
            // A heading with an invalid level is an opaque block (not a locked
            // card), so it keeps the whole document read-only; an unknown block
            // alone no longer does (PR02 locks it), and neither does a `.lossy`
            // block (a locked text block).
            if rich {
                blocks.insert(
                    BlockNoteBlock(
                        node: "heading",
                        props: Self.paragraphProps + [("level", .int(9)), ("isToggleable", .bool(false))],
                        runs: [InlineRun("Broken")], id: "broken"), at: 1)
            }
            ServerStub(owner: owner, state: BlockNoteYjs.encode(blocks, clientID: Self.seedClientID)).install()
            let open = NativeEditorOpen()
            await open.open(viewModel: env.model, isOffline: false, canUpdate: canUpdate)
            guard case .native(let session) = open.route else { return XCTFail("expected a native read-only session") }
            let scope = ReplicaScope(
                serverOrigin: env.model.client.serverOrigin, ownerUserID: owner, org: "docs",
                documentID: env.model.documentID)
            XCTAssertNil(session.input)
            XCTAssertFalse(open.registry.isWritable(scope), "read-only replica must have no journal")
            XCTAssertEqual(session.scope, scope)
            XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .owned(scope))
            open.close()

            // Reopening offline restores the same durable replica in read-only mode with no network.
            MockURLProtocol.lastRequest = nil
            MockURLProtocol.stubHandler = { _ in
                .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
            }
            let offlineOpen = NativeEditorOpen()
            defer { offlineOpen.close() }
            await offlineOpen.open(viewModel: env.model, isOffline: true, canUpdate: canUpdate)
            guard case .native(let restored) = offlineOpen.route else {
                return XCTFail("expected offline restore from durable replica")
            }
            XCTAssertNil(restored.input)
            XCTAssertFalse(offlineOpen.registry.isWritable(scope))
            XCTAssertEqual(restored.scope, scope)
            XCTAssertNil(MockURLProtocol.lastRequest)
        }
    }

    func testReaderPromotedToWriterGetsTypingOnOwnedReopen() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.canUpdate = false
        server.install()
        let readerOpen = NativeEditorOpen()
        await readerOpen.open(viewModel: env.model, isOffline: false, canUpdate: false)
        guard case .native(let readerSession) = readerOpen.route, let scope = readerSession.scope else {
            return XCTFail("expected a read-only durable replica for the reader")
        }
        XCTAssertNil(readerSession.input)
        XCTAssertFalse(readerOpen.registry.isWritable(scope))
        readerOpen.close()

        // Later promoted to writer: reopening the owned replica installs typing.
        server.canUpdate = true
        let writerOpen = NativeEditorOpen()
        defer { writerOpen.close() }
        await writerOpen.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let writerSession) = writerOpen.route else {
            return XCTFail("expected owned replica to reopen")
        }
        XCTAssertNotNil(writerSession.input, "promoted writer must get typing via the owned path")
        XCTAssertTrue(writerOpen.registry.isWritable(scope))
        XCTAssertNil(writerOpen.editUnavailableReason)
    }

    func testLegacyServerGetsNoReplica() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.releaseVersion = "5.0.0"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .unavailable(.openFailed) = open.route else {
            return XCTFail("legacy server must show the retryable error, got \(open.route)")
        }
        XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.replicaDirectory.path))
    }

    func testUnsyncedClassicDraftRoutesToWaitingClassic() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        ServerStub(owner: owner, state: seedState()).install()
        PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://docs.example.org").save(
            PendingDraft(documentID: env.model.documentID, title: "Local", markdown: "Unsynced", updatedAt: Date()))

        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: true, canUpdate: true)
        guard case .waitingClassicEdits = open.route else {
            return XCTFail("a waiting classic draft must open on .waitingClassicEdits")
        }
        XCTAssertNil(MockURLProtocol.lastRequest, "offline waiting route must not issue network calls")
        XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .none)
    }

    // MARK: - Saves

    func testTypingSchedulesADebouncedSaveThatIsSentAndAcknowledged() async throws {
        // PR08b: the save is scheduled when the append's result arrives, an await
        // away; a zero debounce would already have fired by the assertion below.
        let env = makeEnvironment(autosaveInterval: .milliseconds(300))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route, let scope = session.scope else {
            return XCTFail("expected a typeable session")
        }
        XCTAssertTrue(try XCTUnwrap(session.input).replace(range: NSRange(location: 0, length: 0), with: "x"))
        await session.settle()
        XCTAssertTrue(session.hasPendingSave, "journaled but not handed over: the status offers Save")
        let journaled = try XCTUnwrap(env.replicaStore.outbox(for: scope)).updates
        XCTAssertEqual(server.log.count(ofMethod: "PATCH"), 0, "no request before the debounce fires")
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.model.documentID)) }
        XCTAssertFalse(session.hasPendingSave)
        XCTAssertEqual(server.patchedUpdates, journaled, "the journaled bytes are sent verbatim")
        XCTAssertNil(try env.replicaStore.outbox(for: scope), "the server's confirmation is acknowledged durably")
        XCTAssertNil(env.model.saveCoordinator.storedDraft(documentID: env.model.documentID))
        XCTAssertEqual(server.log.count(ofMethod: "PATCH", urlContaining: "/content/"), 0)
        XCTAssertTrue(server.titles.isEmpty, "a body-only native save must not send a title request")
    }

    func testCloseFlushesTheDebouncedSave() async throws {
        let env = makeEnvironment()  // the production 10 s cadence: only the close can send
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a typeable session") }
        XCTAssertTrue(try XCTUnwrap(session.input).replace(range: NSRange(location: 0, length: 0), with: "x"))
        await session.settle()
        open.close()
        XCTAssertNotNil(env.model.saveCoordinator.pendingSave(documentID: env.model.documentID))
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.model.documentID)) }
        XCTAssertEqual(server.patchedUpdates.count, 1)
    }

    /// Text sent after the server went back would land on the restored page, so it goes first.
    func testRestoringAVersionSendsTheOpenEditsFirstThenShowsTheServersPage() async throws {
        let env = makeEnvironment()  // the production 10 s cadence: only the restore can send
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a typeable session") }
        XCTAssertTrue(try XCTUnwrap(session.input).replace(range: NSRange(location: 0, length: 0), with: "x"))
        await session.settle()
        env.model.saveCoordinator.registerOpenEditor(env.model.documentID, owner: open) { open.flushPendingSave() }
        let history = VersionHistoryViewModel(
            client: env.model.client, documentID: env.model.documentID, saveCoordinator: env.model.saveCoordinator,
            signedInUser: env.model.signedInUser)

        let restored = await history.restore(PageVersion(from: 1, to: 2, authors: []))

        XCTAssertNotNil(restored)
        let sent = try XCTUnwrap(server.log.indexOfFirstRequest(method: "PATCH", urlContaining: "/ydoc/"))
        let rolledBack = try XCTUnwrap(server.log.indexOfFirstRequest(method: "POST", urlContaining: "/rollback/"))
        XCTAssertLessThan(sent, rolledBack)

        let peer = try makeDoc(clientID: 7)
        defer { peer.destroy() }
        _ = try BlockNoteWriter(doc: peer).replaceText(block: Self.thirdID, range: 0..<0, with: "restored ")
        server.mutableState = try YStateEncoder.encodeStateAsUpdate(peer)
        open.showRestoredVersion(viewModel: env.model, isOffline: false)
        await waitUntil { self.text(session, block: 2).hasPrefix("restored ") }
        guard case .native(let shown) = open.route else { return XCTFail("the page stays open") }
        XCTAssertTrue(shown === session, "a page open for typing keeps its session, and so its cursor")
    }

    func testAPageThatIsOnlyShownIsReadAgainAfterARestore() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.stateStatus = 503
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        if case .native = open.route { return XCTFail("the page's state was refused") }
        server.stateStatus = 200
        open.showRestoredVersion(viewModel: env.model, isOffline: false)
        await waitUntil {
            if case .native = open.route { return true }
            return false
        }
    }

    /// An undone restore can be answered after the page was left.
    func testAClosedPageIsNotOpenedAgainByARestoreOrItsUndo() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        open.close()

        open.showRestoredVersion(viewModel: env.model, isOffline: false)

        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(open.isOpen)
    }

    func testOfflineTypingSurvivesRelaunchAndIsSentOnReconnect() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let first = NativeEditorOpen()
        await first.open(viewModel: env.model, isOffline: false, canUpdate: true)
        first.close()
        let scope = try XCTUnwrap(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID).scope)

        // Offline: the owned replica restores and types with no request at all.
        server.isOffline = true
        let requests = server.log.methods.count
        let offline = NativeEditorOpen()
        await offline.open(viewModel: env.model, isOffline: true, canUpdate: true)
        guard case .native(let session) = offline.route else { return XCTFail("owned replica must restore offline") }
        XCTAssertEqual(server.log.methods.count, requests, "an offline open never fetches")
        XCTAssertTrue(try XCTUnwrap(session.input).replace(range: NSRange(location: 0, length: 0), with: "off"))
        await session.settle()
        offline.close()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.model.documentID)) }
        XCTAssertNotNil(env.model.saveCoordinator.storedDraft(documentID: env.model.documentID)?.replica)

        // Relaunch: a new coordinator over the same disk restores the edit.
        let relaunched = env.relaunch()
        let reopened = NativeEditorOpen()
        defer { reopened.close() }
        await reopened.open(viewModel: relaunched, isOffline: true, canUpdate: true)
        guard case .native(let restored) = reopened.route else { return XCTFail("relaunch must restore") }
        XCTAssertTrue(text(restored, block: 0).hasPrefix("off"))
        XCTAssertNotNil(restored.input)

        // Reconnect: the replay pass sends the raw bytes and the fetch integrates.
        server.isOffline = false
        await relaunched.saveCoordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(relaunched.saveCoordinator.state(for: relaunched.documentID)) }
        XCTAssertNil(try env.replicaStore.outbox(for: scope))
        XCTAssertNil(relaunched.saveCoordinator.storedDraft(documentID: relaunched.documentID))
        await reopened.refresh(viewModel: relaunched, isOffline: false)
        XCTAssertTrue(text(restored, block: 0).hasPrefix("off"))
        // The server holds nothing the replica lacks: integrating it journals nothing (PR09a).
        XCTAssertEqual(try XCTUnwrap(env.replicaStore.manifest(for: scope)).revision, 1)
    }

    func testOutboxLeftByAnEndedProcessIsHandedOverOnReopen() async throws {
        let env = makeEnvironment(autosaveInterval: .zero)
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")  // journaled, never enqueued: no draft
        XCTAssertNil(env.model.saveCoordinator.storedDraft(documentID: env.model.documentID))
        let server = ServerStub(owner: owner, state: seedState())
        server.isOffline = true
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: true, canUpdate: true)
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.model.documentID)) }
        XCTAssertNotNil(env.model.saveCoordinator.storedDraft(documentID: env.model.documentID)?.replica)
        XCTAssertEqual(try env.replicaStore.outbox(for: scope)?.updates.count, 1)
    }

    // MARK: - Sign-in generation guards

    func testAccountSwitchDuringTheRawFetchIsRefused() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        let gate = MockURLProtocol.ResponseGate()
        server.stateGate = gate
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        let opening = Task { await open.open(viewModel: env.model, isOffline: false, canUpdate: true) }
        await waitUntil { server.log.count(ofMethod: "GET", urlContaining: "/collaboration/ydoc/") == 1 }
        SignedInUserStore(userDefaults: env.defaults).remember(UUID())
        gate.open()
        await opening.value
        guard case .loading = open.route else {
            return XCTFail("a fetch for the previous account must leave the route to the newer open")
        }
        XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .none)
        XCTAssertFalse(FileManager.default.fileExists(atPath: env.replicaDirectory.path), "no replica was seeded")
    }

    func testSignInChangeDuringIntegrationDropsTheServerState() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        let server = ServerStub(owner: owner, state: seedState())
        let gate = MockURLProtocol.ResponseGate()
        server.stateGate = gate
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        let opening = Task { await open.open(viewModel: env.model, isOffline: false, canUpdate: true) }
        await waitUntil { server.log.count(ofMethod: "GET", urlContaining: "/collaboration/ydoc/") == 1 }
        // The view's reaction to `SessionStore.signInGeneration`: close, then reopen.
        open.close()
        SignedInUserStore(userDefaults: env.defaults).remember(UUID())
        gate.open()
        await opening.value
        XCTAssertEqual(try env.replicaStore.manifest(for: scope)?.revision, 1, "nothing integrated after the change")
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .preservedUnavailable = open.route else { return XCTFail("the new account must not see it") }
    }

    func testMismatchedOwnerDoesNotSeedAnotherAccountsDraftTitle() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "secret body")
        let draftStore = PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://docs.example.org")
        let manifest = try XCTUnwrap(env.replicaStore.manifest(for: scope))
        draftStore.save(
            PendingDraft(
                documentID: env.model.documentID,
                title: "Previous Owner Secret Title",
                markdown: "",
                updatedAt: Date(),
                replica: ReplicaDraftReference(manifest: manifest, markdown: "")
            ))
        SignedInUserStore(userDefaults: env.defaults).remember(UUID())
        env.model.title = ""

        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: true, canUpdate: true)
        guard case .preservedUnavailable = open.route else {
            return XCTFail("a foreign-owned replica must stay preservedUnavailable")
        }
        XCTAssertNotEqual(env.model.title, "Previous Owner Secret Title")
        XCTAssertNotEqual(
            env.model.nativeEnqueueInputs(cached: nil, draft: nil, fallbackTitle: "").title,
            "Previous Owner Secret Title")
    }

    func testAccountChangeBeforeTheDebouncedSaveRefusesToSend() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route, let scope = session.scope else {
            return XCTFail("expected a typeable session")
        }
        XCTAssertTrue(try XCTUnwrap(session.input).replace(range: NSRange(location: 0, length: 0), with: "x"))
        await session.settle()
        SignedInUserStore(userDefaults: env.defaults).remember(UUID())
        open.flushPendingSave()
        guard case .failed = env.model.saveCoordinator.state(for: env.model.documentID) else {
            return XCTFail("the refused capture must report a failure, not a save")
        }
        XCTAssertNotNil(session.input?.noticeKey, "authoring stops once the capture is refused")
        XCTAssertNil(env.model.saveCoordinator.pendingSave(documentID: env.model.documentID))
        XCTAssertEqual(server.log.count(ofMethod: "PATCH"), 0)
        XCTAssertEqual(try env.replicaStore.outbox(for: scope)?.updates.count, 1, "the edit stays durable")
    }

    func testCloseDuringReauthenticationKeepsTheJournalForTheReopen() async throws {
        let env = makeEnvironment()  // the production 10 s cadence: only the close flushes
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route, let scope = session.scope else {
            return XCTFail("expected a typeable session")
        }
        XCTAssertTrue(try XCTUnwrap(session.input).replace(range: NSRange(location: 0, length: 0), with: "x"))
        await session.settle()
        // `noteSessionCookiesReplaced`: the identity is forgotten and the view closes and reopens.
        let identity = SignedInUserStore(userDefaults: env.defaults)
        identity.clear()
        open.close()
        if case .failed = env.model.saveCoordinator.state(for: env.model.documentID) {
            XCTFail("an unknown account is not a refused capture")
        }
        XCTAssertEqual(try env.replicaStore.outbox(for: scope)?.updates.count, 1, "the edit stays durable")
        await open.open(viewModel: env.model, isOffline: true, canUpdate: true)
        guard case .preservedUnavailable = open.route else { return XCTFail("unknown account: read-only") }
        // `signIn` remembers the confirmed (same) account before its own bump.
        identity.remember(owner)
        open.close()
        await open.open(viewModel: env.model, isOffline: true, canUpdate: true)
        guard case .native(let reopened) = open.route else { return XCTFail("the same account types again") }
        XCTAssertNotNil(reopened.input)
        XCTAssertTrue(reopened.hasPendingSave, "the reopen hands the journaled edit over")
        open.flushPendingSave()
        XCTAssertNotNil(env.model.saveCoordinator.pendingSave(documentID: env.model.documentID))
    }

    func testAFlushWithTheAccountUnknownStaysSavedOnThisDevice() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        ServerStub(owner: owner, state: seedState()).install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a typeable session") }
        XCTAssertTrue(try XCTUnwrap(session.input).replace(range: NSRange(location: 0, length: 0), with: "x"))
        await session.settle()
        let identity = SignedInUserStore(userDefaults: env.defaults)
        identity.clear()  // a sign-out or cookie handover the view has not reacted to yet
        open.flushPendingSave()
        XCTAssertTrue(session.hasPendingSave, "nothing was handed over: the status still offers Save")
        XCTAssertNil(env.model.saveCoordinator.pendingSave(documentID: env.model.documentID))
        identity.remember(owner)
        open.saveNow(viewModel: env.model)  // the status tap hands it over once the account is known
        XCTAssertFalse(session.hasPendingSave)
        XCTAssertNotNil(env.model.saveCoordinator.storedDraft(documentID: env.model.documentID)?.replica)
    }

    func testAClosedOpenNeverRecachesTheServerCopy() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        try seedReplica(env, typed: "x")
        let server = ServerStub(owner: owner, state: seedState())
        let gate = MockURLProtocol.ResponseGate()
        server.contentGate = gate
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        // Not the view's `.task`: nothing cancels this one, as for a reopen task.
        let opening = Task { await open.open(viewModel: env.model, isOffline: false, canUpdate: true) }
        await waitUntil { server.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1 }
        open.close()  // a sign-out or sign-in change
        gate.open()
        await opening.value
        XCTAssertNil(env.model.contentCache.content(for: env.model.documentID))
    }

    func testADeletedDocumentNeverRecachesTheServerCopy() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        try seedReplica(env, typed: "x")
        let server = ServerStub(owner: owner, state: seedState())
        let gate = MockURLProtocol.ResponseGate()
        server.contentGate = gate
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        let opening = Task { await open.open(viewModel: env.model, isOffline: false, canUpdate: true) }
        await waitUntil { server.log.count(ofMethod: "GET", urlContaining: "formatted-content") == 1 }
        env.model.handleDidDelete()
        gate.open()
        await opening.value
        XCTAssertNil(env.model.contentCache.content(for: env.model.documentID))
    }

    // MARK: - Marker leftovers

    func testACorruptReplicaWithoutAMarkerNeverFallsBackToClassic() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        XCTAssertTrue(env.ownership.clear(scope), "a repair that skipped the folder dropped it")
        try Data("damaged".utf8).write(to: try manifestURL(env, scope))
        ServerStub(owner: owner, state: seedState()).install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .preservedUnavailable = open.route else {
            return XCTFail("the classic writer must never open over replica data")
        }
    }

    func testMarkerWithoutReplicaIsReseededFromTheServer() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: nil)
        try env.replicaStore.remove(for: scope)
        XCTAssertTrue(env.ownership.mark(scope), "a crash between the marker and the manifest")
        ServerStub(owner: owner, state: seedState()).install()
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("the marker must be re-seeded") }
        XCTAssertNotNil(session.input)
        XCTAssertEqual(try env.replicaStore.manifest(for: scope)?.revision, 0)
        XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .owned(scope))
    }

    func testMarkerWithoutReplicaIsKeptWhileUnsyncedWorkExists() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: nil)
        try env.replicaStore.remove(for: scope)
        XCTAssertTrue(env.ownership.mark(scope))
        PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://docs.example.org").save(
            PendingDraft(
                documentID: env.model.documentID, title: "Local", markdown: "Unsynced", updatedAt: Date()))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .preservedUnavailable = open.route else { return XCTFail("the marker must stay read-only") }
        XCTAssertEqual(open.editUnavailableReason, .preservedUnavailable)
        XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .owned(scope))
        XCTAssertNil(MockURLProtocol.lastRequest)
    }

    func testRepairRebuildsCorruptMarkerDataFromTheManifests() throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        // A folder with no manifest never committed an edit and claims nothing.
        try FileManager.default.createDirectory(
            at: env.replicaDirectory.appendingPathComponent("interrupted-create"), withIntermediateDirectories: true)
        env.defaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
        let coordinator = env.model.saveCoordinator
        XCTAssertTrue(coordinator.needsOwnershipRepair)
        XCTAssertEqual(coordinator.nativeOwnership(documentID: scope.documentID), .unreadable)
        XCTAssertTrue(coordinator.repairReplicaOwnership())
        XCTAssertFalse(coordinator.needsOwnershipRepair)
        XCTAssertEqual(coordinator.nativeOwnership(documentID: scope.documentID), .owned(scope))
        XCTAssertEqual(coordinator.nativeOwnership(documentID: UUID()), .none)
    }

    func testRepairRebuildsLostMarkerDataAndKeepsAReadableOwner() throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        env.defaults.removeObject(forKey: "dev.llun.Schrift.replicaOwnership")
        let coordinator = env.model.saveCoordinator
        XCTAssertTrue(coordinator.needsOwnershipRepair, "replica files without marker data")
        XCTAssertTrue(coordinator.repairReplicaOwnership())
        XCTAssertEqual(coordinator.nativeOwnership(documentID: scope.documentID), .owned(scope))
        // A readable marker for another account is never replaced by a repair.
        let other = ReplicaScope(
            serverOrigin: scope.serverOrigin, ownerUserID: UUID(), org: "docs", documentID: UUID())
        XCTAssertTrue(env.ownership.mark(other))
        XCTAssertTrue(
            env.ownership.repair(from: [
                ReplicaScope(
                    serverOrigin: scope.serverOrigin, ownerUserID: owner, org: "docs", documentID: other.documentID)
            ]))
        XCTAssertEqual(coordinator.nativeOwnership(documentID: other.documentID), .owned(other))
    }

    func testRepairKeepsADraftedDocumentWhoseFolderIsGone() throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        let coordinator = env.model.saveCoordinator
        try coordinator.enqueueReplica(adapter: ReplicaSaveAdapter(store: env.replicaStore, scope: scope), title: "T")
        try FileManager.default.removeItem(at: try manifestURL(env, scope).deletingLastPathComponent())
        env.defaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
        XCTAssertTrue(coordinator.repairReplicaOwnership())
        XCTAssertEqual(
            env.ownership.owner(documentID: scope.documentID, serverOrigin: scope.serverOrigin), .owned(scope))
    }

    func testRepairRefusesWhileAFolderCannotBeRead() throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        try Data("damaged".utf8).write(to: try manifestURL(env, scope))
        XCTAssertThrowsError(try env.replicaStore.restore(for: scope)) {
            XCTAssertEqual($0 as? ReplicaStoreError, .corrupt)  // and quarantined
        }
        env.defaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
        let coordinator = env.model.saveCoordinator
        XCTAssertFalse(coordinator.repairReplicaOwnership())
        XCTAssertEqual(coordinator.nativeOwnership(documentID: scope.documentID), .unreadable)
    }

    func testRepairChoosesTheScopeWithUnsentEditsWhateverTheFolderOrder() throws {
        // Folder order follows the scope digests, so a first-wins choice is wrong in about half.
        for typedOwner in [true, false, true, false, true, false, true, false] {
            let env = makeEnvironment()
            defer { env.clean() }
            let mine = try seedReplica(env, typed: typedOwner ? "x" : nil)
            let theirs = try seedForeignReplica(env, typed: !typedOwner)
            env.defaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
            XCTAssertTrue(env.model.saveCoordinator.repairReplicaOwnership())
            XCTAssertEqual(
                env.model.saveCoordinator.nativeOwnership(documentID: mine.documentID),
                .owned(typedOwner ? mine : theirs))
        }
    }

    func testRepairLeavesAnAmbiguousDocumentUnreadable() throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let mine = try seedReplica(env, typed: nil)
        try seedForeignReplica(env, typed: false)
        env.defaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
        XCTAssertFalse(env.model.saveCoordinator.repairReplicaOwnership())
        XCTAssertEqual(env.model.saveCoordinator.nativeOwnership(documentID: mine.documentID), .unreadable)
    }

    func testSettingAsideAnUnreadableFolderKeepsItsBytesAndRepairs() throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        let folder = try manifestURL(env, scope).deletingLastPathComponent()
        try Data("damaged".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try env.replicaStore.restore(for: scope))  // quarantined
        env.defaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
        let coordinator = env.model.saveCoordinator
        XCTAssertFalse(coordinator.repairReplicaOwnership())
        XCTAssertTrue(coordinator.hasUnreadableReplicaFolders)
        let files = try FileManager.default.subpathsOfDirectory(atPath: folder.path).sorted()

        XCTAssertTrue(coordinator.setAsideUnreadableReplicasAndRepair())

        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path), "never read as a replica again")
        let setAside = env.directory.appendingPathComponent("ReplicaDraftsSetAside")
        let moved = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: setAside.path).first)
        XCTAssertEqual(
            try FileManager.default.subpathsOfDirectory(atPath: setAside.appendingPathComponent(moved).path).sorted(),
            files, "every byte is kept")
        XCTAssertFalse(coordinator.needsOwnershipRepair)
        XCTAssertFalse(coordinator.hasUnreadableReplicaFolders)
        XCTAssertEqual(coordinator.nativeOwnership(documentID: UUID()), .none, "other documents are editable again")
    }

    func testSettingAsideMovesNothingWhileTheDraftStoreIsUnreadable() throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        let folder = try manifestURL(env, scope).deletingLastPathComponent()
        try Data("damaged".utf8).write(to: folder.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try env.replicaStore.restore(for: scope))  // quarantined
        let coordinator = env.model.saveCoordinator
        XCTAssertTrue(coordinator.hasUnreadableReplicaFolders)
        env.defaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.pendingDrafts")
        XCTAssertTrue(coordinator.hasUnreadableDrafts)

        XCTAssertFalse(coordinator.setAsideUnreadableReplicasAndRepair())

        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path), "the one-way move never happened")
        XCTAssertTrue(coordinator.hasUnreadableReplicaFolders)
    }

    func testASetAsideDocumentWithADraftStaysReadOnly() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "x")
        let coordinator = env.model.saveCoordinator
        try coordinator.enqueueReplica(adapter: ReplicaSaveAdapter(store: env.replicaStore, scope: scope), title: "T")
        try Data("damaged".utf8).write(to: try manifestURL(env, scope))
        XCTAssertThrowsError(try env.replicaStore.restore(for: scope))
        env.defaults.set(Data([0xff]), forKey: "dev.llun.Schrift.replicaOwnership")
        XCTAssertTrue(coordinator.setAsideUnreadableReplicasAndRepair())
        XCTAssertEqual(coordinator.nativeOwnership(documentID: scope.documentID), .owned(scope))
        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: true, canUpdate: true)
        guard case .preservedUnavailable = open.route else { return XCTFail("its draft keeps it read-only") }
    }

    func testOpeningCheckpointedServerIDDoesNotSeedClearOrOwnReplica() async throws {
        // 1. Path A: serverID has no ownership yet, create is checkpointed -> must not seed or own.
        do {
            let env = makeEnvironment(serverOrigin: "https://docs.example.org")
            defer { env.clean() }
            let server = ServerStub(owner: owner, state: seedState())
            server.install()
            let localDoc = env.model.saveCoordinator.createLocalDocument(
                title: "Local", parentID: nil, ownerUserID: owner, seedMarkdown: "Offline seed")
            var record = try XCTUnwrap(
                PendingDocumentCreateStore(userDefaults: env.defaults).create(for: localDoc.id))
            record.syncedServerID = env.model.documentID
            PendingDocumentCreateStore(userDefaults: env.defaults).save(record)
            // Reload coordinator so mirror sees checkpointed record.
            let relaunchedModel = EditorViewModel(
                client: env.model.client, documentID: env.model.documentID, title: env.model.title,
                saveCoordinator: DocumentSaveCoordinator(
                    client: env.model.client,
                    draftStore: PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://docs.example.org"),
                    replicaStore: env.replicaStore,
                    contentCache: env.model.contentCache,
                    createStore: PendingDocumentCreateStore(userDefaults: env.defaults),
                    deleteStore: PendingDocumentDeleteStore(userDefaults: env.defaults),
                    listCache: env.model.listCache,
                    serverOrigin: env.model.client.serverOrigin,
                    backgroundTasks: .noop, sleep: neverSleep),
                signedInUser: env.model.signedInUser,
                contentCache: env.model.contentCache,
                childrenCache: env.model.childrenCache,
                listCache: env.model.listCache,
                availability: env.model.availability)
            let scope = ReplicaScope(
                serverOrigin: relaunchedModel.client.serverOrigin, ownerUserID: owner, org: "docs",
                documentID: relaunchedModel.documentID)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: relaunchedModel, isOffline: true, canUpdate: true)
            guard case .waitingClassicEdits = open.route else {
                return XCTFail("checkpointed serverID without server replica must route to .waitingClassicEdits")
            }
            XCTAssertNil(try env.replicaStore.manifest(for: scope))
            XCTAssertEqual(relaunchedModel.saveCoordinator.nativeOwnership(documentID: scope.documentID), .none)
        }

        // 2. Path B: serverID has ownership marker without manifest while create is checkpointed -> must not clear.
        do {
            let env = makeEnvironment()
            defer { env.clean() }
            let server = ServerStub(owner: owner, state: seedState())
            server.install()
            let localDoc = env.model.saveCoordinator.createLocalDocument(
                title: "Local", parentID: nil, ownerUserID: owner, seedMarkdown: "Offline seed")
            let creates = PendingDocumentCreateStore(userDefaults: env.defaults)
            var record = try XCTUnwrap(creates.create(for: localDoc.id))
            record.syncedServerID = env.model.documentID
            creates.save(record)
            let scope = ReplicaScope(
                serverOrigin: env.model.client.serverOrigin, ownerUserID: owner, org: "docs",
                documentID: env.model.documentID)
            XCTAssertTrue(env.ownership.mark(scope))
            let relaunchedCoordinator = DocumentSaveCoordinator(
                client: env.model.client,
                draftStore: PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://docs.example.org"),
                replicaStore: env.replicaStore,
                contentCache: env.model.contentCache,
                createStore: creates,
                deleteStore: PendingDocumentDeleteStore(userDefaults: env.defaults),
                listCache: env.model.listCache,
                backgroundTasks: .noop, sleep: neverSleep)
            let relaunchedModel = EditorViewModel(
                client: env.model.client, documentID: env.model.documentID, title: env.model.title,
                saveCoordinator: relaunchedCoordinator,
                signedInUser: env.model.signedInUser,
                contentCache: env.model.contentCache,
                childrenCache: env.model.childrenCache,
                listCache: env.model.listCache,
                availability: env.model.availability)
            let open = NativeEditorOpen()
            defer { open.close() }
            await open.open(viewModel: relaunchedModel, isOffline: false, canUpdate: true)
            guard case .preservedUnavailable = open.route else {
                return XCTFail("checkpointed serverID with ownership marker must stay preservedUnavailable")
            }
            XCTAssertEqual(relaunchedCoordinator.nativeOwnership(documentID: scope.documentID), .owned(scope))
            XCTAssertNil(try env.replicaStore.manifest(for: scope))
        }
    }

    // MARK: - Native live gate (PR09a)

    /// The socket opens only with a Docs 6 socket and `abilities.update`; the
    /// production journal then publishes a keystroke after its append, on both
    /// the seeded and the owned route.
    func testNativeLiveDialsOnlyWhenTheGateHoldsAndPublishesJournaledTyping() async throws {
        let cases: [(canUpdate: Bool, socket: Bool, owned: Bool, dials: Bool)] = [
            (true, true, false, true), (true, true, true, true),
            (false, true, false, false), (true, false, false, false),
        ]
        for gate in cases {
            let env = makeEnvironment()
            let server = ServerStub(owner: owner, state: seedState())
            server.collaborationWsUrl = gate.socket ? "wss://docs.example.org/collaboration/ws/" : nil
            server.install()
            if gate.owned { try seedReplica(env, typed: nil) }
            let spy = ManagerSocketFactorySpy()
            let open = NativeEditorOpen()
            open.collaboration = DocumentCollaborationManager(
                serverBaseURL: URL(string: "https://docs.example.org/api/v1.0/")!, cookieProvider: { [] },
                featureEnabled: { true }, isOffline: { false },
                socketFactory: spy.factory)
            await open.open(viewModel: env.model, isOffline: false, canUpdate: gate.canUpdate)
            guard case .native(let session) = open.route else {
                return XCTFail("expected a native session \(gate) \(open.route)")
            }
            // The binding reads the replica's state vector before it dials.
            if gate.dials {
                await waitUntil { spy.sockets.count == 1 }
            } else {
                await waitAndConfirmNever { !spy.sockets.isEmpty }
            }
            if let socket = spy.sockets.first {
                XCTAssertEqual(
                    spy.requests.first?.url?.absoluteString,
                    "wss://docs.example.org/collaboration/ws/v1/docs/\(env.model.documentID.uuidString.lowercased())")
                session.textView.selectedRange = NSRange(location: 0, length: 0)
                session.input?.textViewDidChangeSelection(session.textView)
                session.textView.insertText("x")
                await session.settle()
                await waitUntil {
                    socket.sentFrames.contains { frame in
                        frame.first == 0
                            && (try? SyncMessage(decodingPayload: Data(frame.dropFirst())))?.step == .update
                    }
                }
                open.close()
                await waitUntil { socket.cancelCloseCode == .goingAway }
            } else {
                open.close()
            }
            env.clean()
        }
    }

    /// S4: the navigation row can be stale (an account switch, a cached row).
    /// An online open asks the server, so a row that still says writer for a
    /// document the account can now only read gets no typing and no socket,
    /// on both the seeded and the owned route.
    func testAStaleWritableRowIsCheckedWithTheServerBeforeTypingOrLive() async throws {
        for owned in [false, true] {
            let env = makeEnvironment()
            let server = ServerStub(owner: owner, state: seedState())
            server.collaborationWsUrl = "wss://docs.example.org/collaboration/ws/"
            server.canUpdate = false
            server.install()
            if owned { try seedReplica(env, typed: nil) }
            let spy = ManagerSocketFactorySpy()
            let open = NativeEditorOpen()
            open.collaboration = DocumentCollaborationManager(
                serverBaseURL: URL(string: "https://docs.example.org/api/v1.0/")!, cookieProvider: { [] },
                featureEnabled: { true }, isOffline: { false },
                socketFactory: spy.factory)
            await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
            guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
            if owned {
                // Typing started offline-first from the row; the answer downgrades it.
                await session.settle()
                XCTAssertFalse(session.state.writable, "the server says reader: the replica is read-only")
            } else {
                let scope = ReplicaScope(
                    serverOrigin: env.model.client.serverOrigin, ownerUserID: owner, org: "docs",
                    documentID: env.model.documentID)
                XCTAssertNil(session.input, "the server says reader: no typing")
                XCTAssertFalse(open.registry.isWritable(scope), "the server says reader: no journal")
                XCTAssertEqual(
                    env.model.saveCoordinator.nativeOwnership(documentID: env.model.documentID), .owned(scope))
            }
            XCTAssertTrue(
                VersionHistoryViewModel(
                    client: env.model.client, documentID: env.model.documentID,
                    saveCoordinator: env.model.saveCoordinator, signedInUser: env.model.signedInUser
                ).isReader, "a reader is not offered Restore (owned: \(owned))")
            await waitAndConfirmNever { !spy.sockets.isEmpty }
            open.close()
            env.clean()
        }
    }

    /// A failed abilities request is not a reader answer: the open keeps the
    /// row's ability, types and saves, on both routes (the server still
    /// refuses a real reader's save).
    func testAFailedAbilitiesRequestKeepsTheRowsAbility() async throws {
        for owned in [false, true] {
            let env = makeEnvironment()
            let server = ServerStub(owner: owner, state: seedState())
            server.detailFails = true
            server.install()
            if owned { try seedReplica(env, typed: nil) }
            let open = NativeEditorOpen()
            await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
            guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
            XCTAssertNotNil(session.input, "typing stays on (owned: \(owned))")
            await session.settle()
            XCTAssertTrue(session.state.writable, "the replica stays writable (owned: \(owned))")
            open.close()
            env.clean()
        }
    }

    /// An unanswered ability is not a licence to write live: the row's `abilities.update` may be
    /// another account's, so no socket dials until the server says writer. Typing and HTTP saving
    /// stay on (the server still refuses a real reader's save).
    func testAFailedAbilitiesRequestDialsNoLiveSocket() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.collaborationWsUrl = "wss://docs.example.org/collaboration/ws/"
        server.detailFails = true
        server.install()
        try seedReplica(env, typed: nil)
        let spy = ManagerSocketFactorySpy()
        let open = NativeEditorOpen()
        open.collaboration = DocumentCollaborationManager(
            serverBaseURL: URL(string: "https://docs.example.org/api/v1.0/")!, cookieProvider: { [] },
            featureEnabled: { true }, isOffline: { false },
            socketFactory: spy.factory)
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
        await session.settle()
        XCTAssertTrue(session.state.writable, "typing and HTTP saving stay on")
        await waitAndConfirmNever { !spy.sockets.isEmpty }
        open.close()
    }

    /// PR13b review Z2c: a 403, a 404 or an answer naming another document is
    /// a reader answer: the owned route stops writing and dials no socket.
    func testAForbiddenMissingOrMismatchedAbilitiesAnswerIsAReader() async throws {
        for answer in ["403", "404", "mismatch"] {
            let env = makeEnvironment()
            let server = ServerStub(owner: owner, state: seedState())
            server.collaborationWsUrl = "wss://docs.example.org/collaboration/ws/"
            if answer == "mismatch" { server.detailID = UUID() } else { server.detailStatus = Int(answer)! }
            server.install()
            try seedReplica(env, typed: nil)
            let spy = ManagerSocketFactorySpy()
            let open = NativeEditorOpen()
            open.collaboration = DocumentCollaborationManager(
                serverBaseURL: URL(string: "https://docs.example.org/api/v1.0/")!, cookieProvider: { [] },
                featureEnabled: { true }, isOffline: { false },
                socketFactory: spy.factory)
            await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
            guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
            await session.settle()
            XCTAssertFalse(session.state.writable, answer)
            await waitAndConfirmNever { !spy.sockets.isEmpty }
            open.close()
            env.clean()
        }
    }

    /// PR13b review R1: a missing route (an HTML 404 from a proxy during a rollout), an
    /// unreadable body and a timeout are not the server's answer about the document. The writer
    /// stays writable and nothing is remembered as a denial, on both routes.
    func testAnUnansweredAbilitiesRequestIsNotAReaderAnswer() async throws {
        for failure in [ServerStub.DetailFailure.routeNotFound, .decoding, .timeout] {
            for owned in [false, true] {
                let env = makeEnvironment()
                let server = ServerStub(owner: owner, state: seedState())
                server.detailFailure = failure
                server.install()
                if owned { try seedReplica(env, typed: nil) }
                let open = NativeEditorOpen()
                await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
                guard case .native(let session) = open.route else {
                    return XCTFail("expected a native session (\(failure), owned: \(owned))")
                }
                XCTAssertNotNil(session.input, "typing stays on (\(failure), owned: \(owned))")
                await session.settle()
                XCTAssertTrue(session.state.writable, "the replica stays writable (\(failure), owned: \(owned))")
                let scope = try XCTUnwrap(session.scope)
                XCTAssertFalse(
                    env.model.saveCoordinator.isNativeReader(scope), "no denial (\(failure), owned: \(owned))")
                open.close()
                env.clean()
            }
        }
    }

    /// PR13b review R2: a writer answer on the unowned route lifts a remembered denial, so the
    /// open types and dials live again.
    func testAWriterAnswerOnTheUnownedRouteClearsARememberedDenial() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.collaborationWsUrl = "wss://docs.example.org/collaboration/ws/"
        server.install()
        let scope = ReplicaScope(
            serverOrigin: env.model.client.serverOrigin, ownerUserID: owner, org: "docs",
            documentID: env.model.documentID)
        env.model.saveCoordinator.noteNativeReader(scope)
        XCTAssertTrue(env.model.saveCoordinator.isNativeReader(scope))
        let spy = ManagerSocketFactorySpy()
        let open = NativeEditorOpen()
        open.collaboration = DocumentCollaborationManager(
            serverBaseURL: URL(string: "https://docs.example.org/api/v1.0/")!, cookieProvider: { [] },
            featureEnabled: { true }, isOffline: { false },
            socketFactory: spy.factory)
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
        XCTAssertNotNil(session.input, "the writer answer types again")
        XCTAssertFalse(env.model.saveCoordinator.isNativeReader(scope), "the writer answer lifts the denial")
        await waitUntil { spy.sockets.count == 1 }
        open.close()
    }

    /// PR13b review Z2d: a headless denial makes the open a reader; lifting it later never dials
    /// a socket for a surface that stays read-only (it recovers on reopen).
    func testALiftedDenialNeverDialsLiveForAReadOnlyOpen() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        let spy = ManagerSocketFactorySpy()
        let (open, session) = try await liveOpen(env, server: server, spy: spy)
        defer { open.close() }
        XCTAssertTrue(session.state.writable)
        let scope = try XCTUnwrap(session.scope)
        // The coordinator is the one RootView hands the registry to.
        env.model.saveCoordinator.nativeSessions = open.registry
        env.model.saveCoordinator.noteNativeReader(scope)
        await waitUntil { !session.state.writable }
        await waitUntil { spy.sockets.first?.cancelCloseCode == .goingAway }
        // The server says writer again: the denial is lifted, the surface stays read-only.
        env.model.saveCoordinator.clearNativeReader(scope)
        XCTAssertFalse(env.model.saveCoordinator.isNativeReader(scope))
        await open.refresh(viewModel: env.model, isOffline: false)
        XCTAssertFalse(session.state.writable, "a lifted denial never makes the surface writable")
        await waitAndConfirmNever(timeout: 1.5) { spy.sockets.count > 1 }
    }

    /// PR13b review Z2c: a denial a headless media commit learned keeps the
    /// editor off the live socket while the server does not answer.
    func testARememberedMediaDenialKeepsTheOpenOffTheSocket() async throws {
        let env = makeEnvironment()
        let server = ServerStub(owner: owner, state: seedState())
        server.collaborationWsUrl = "wss://docs.example.org/collaboration/ws/"
        server.detailFails = true
        server.install()
        env.model.saveCoordinator.noteNativeReader(try seedReplica(env, typed: nil))
        let spy = ManagerSocketFactorySpy()
        let open = NativeEditorOpen()
        open.collaboration = DocumentCollaborationManager(
            serverBaseURL: URL(string: "https://docs.example.org/api/v1.0/")!, cookieProvider: { [] },
            featureEnabled: { true }, isOffline: { false },
            socketFactory: spy.factory)
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native = open.route else { return XCTFail("expected a native session") }
        await waitAndConfirmNever { !spy.sockets.isEmpty }
        open.close()
        env.clean()
    }

    // MARK: - Mid-session changes (PR09b)

    private func liveOpen(
        _ env: Environment, server: ServerStub, spy: ManagerSocketFactorySpy
    ) async throws -> (NativeEditorOpen, NativeEditorSession) {
        server.collaborationWsUrl = "wss://docs.example.org/collaboration/ws/"
        server.install()
        let open = NativeEditorOpen()
        open.collaboration = DocumentCollaborationManager(
            serverBaseURL: URL(string: "https://docs.example.org/api/v1.0/")!, cookieProvider: { [] },
            featureEnabled: { true }, isOffline: { false },
            socketFactory: spy.factory)
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else {
            XCTFail("expected a native session")
            throw CancellationError()
        }
        await waitUntil { spy.sockets.count == 1 }
        return (open, session)
    }

    /// A permission change closes the socket with 1000; the open asks the
    /// server again, and a reader answer makes every surface read-only through
    /// `setWritable(nil)` with no socket left.
    func testAPermissionResetToReaderMakesTheOpenReadOnlyWithoutASocket() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        let spy = ManagerSocketFactorySpy()
        let (open, session) = try await liveOpen(env, server: server, spy: spy)
        defer { open.close() }
        XCTAssertTrue(session.state.writable)
        server.canUpdate = false
        try XCTUnwrap(spy.sockets.first).serverClose(code: .normalClosure)
        await waitUntil { !session.state.writable }
        await waitAndConfirmNever(timeout: 1.5) { spy.sockets.count > 1 }
    }

    /// A web re-login bumps the sign-in generation before the new cookies land:
    /// the live binding must not dial or send for the old account in that gap.
    func testASignInGenerationBumpStopsLiveDialingAndFrames() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let clock = SignInGenerationClock()
        env.model.saveCoordinator.signInIsCurrent = { clock.isCurrent() }
        let server = ServerStub(owner: owner, state: seedState())
        let spy = ManagerSocketFactorySpy()
        let (open, session) = try await liveOpen(env, server: server, spy: spy)
        defer { open.close() }
        let socket = try XCTUnwrap(spy.sockets.first)
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("a")
        await session.settle()
        await waitUntil { self.updateCount(socket) == 1 }
        // The re-login starts: the generation moves before the cookies do.
        clock.beginSwitch()
        session.textView.insertText("b")
        await session.settle()
        await waitAndConfirmNever(timeout: 1) { self.updateCount(socket) > 1 }
        // A drop redials after the backoff: nothing dials for the old account.
        socket.failTransport()
        await waitAndConfirmNever(timeout: 2.5) { spy.sockets.count > 1 }
    }

    /// O2: a push of the same document opens a second editor before the
    /// first closes; once the first is gone, the second's typing still goes
    /// live (the binding takes the latest open's dialer).
    func testASecondOpenOfTheSameDocumentKeepsLiveAfterTheFirstCloses() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        let spy = ManagerSocketFactorySpy()
        let (first, _) = try await liveOpen(env, server: server, spy: spy)
        let second = NativeEditorOpen()
        second.registry = first.registry
        second.collaboration = first.collaboration
        defer { second.close() }
        await second.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = second.route else { return XCTFail("expected a native session") }
        first.close()
        let socket = try XCTUnwrap(spy.sockets.first)
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("s")
        await session.settle()
        await waitUntil {
            socket.sentFrames.contains { frame in
                frame.first == 0 && (try? SyncMessage(decodingPayload: Data(frame.dropFirst())))?.step == .update
            }
        }
    }

    // MARK: - Step 1: Title saving, conflict resolution, subpages & shell hooks

    func testNativeTitleEditDebouncesAndSavesTitleOnlyThenSurvivesRelaunch() async throws {
        let env = makeEnvironment(autosaveInterval: .milliseconds(50))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Original Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native = open.route else { return XCTFail("expected a native session") }

        open.updateTitle("Renamed Title", viewModel: env.model)
        XCTAssertEqual(env.model.title, "Renamed Title")

        await waitUntil { server.titles.contains("Renamed Title") }
        XCTAssertTrue(
            server.patchedUpdates.isEmpty, "title-only save with empty body outbox must not emit an empty Yjs PATCH")
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.documentID)) }

        // Offline title edit flushes cleanly and survives a relaunch before reconnecting.
        server.isOffline = true
        open.updateTitle("Offline Edited Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }
        open.close()

        let relaunched = env.relaunch()
        let open2 = NativeEditorOpen()
        defer { open2.close() }
        relaunched.seedNativeMetadataIfNeeded()
        XCTAssertEqual(relaunched.title, "Offline Edited Title")
        server.isOffline = false
        await open2.open(viewModel: relaunched, isOffline: false, canUpdate: true)
        await relaunched.saveCoordinator.syncPendingDrafts()
        await waitUntil { server.titles.contains("Offline Edited Title") }
        XCTAssertEqual(relaunched.title, "Offline Edited Title")
    }

    /// Two tabs or windows on one page share its save scheduler, which the first one made: a
    /// rename in the second must still be the title it saves.
    func testATitleTypedInTheSecondOfTwoOpenPagesIsSaved() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Original Title"
        server.install()
        let first = NativeEditorOpen()
        defer { first.close() }
        env.model.seedNativeMetadataIfNeeded()
        await first.open(viewModel: env.model, isOffline: false, canUpdate: true)
        let secondModel = EditorViewModel(
            client: env.model.client, documentID: env.documentID, title: "List title",
            saveCoordinator: env.model.saveCoordinator, signedInUser: env.model.signedInUser,
            contentCache: env.model.contentCache, childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            listCache: DocumentCacheStore(userDefaults: env.defaults), autosaveInterval: .seconds(30),
            availability: OnlineAvailability(userDefaults: env.defaults))
        let second = NativeEditorOpen()
        second.registry = first.registry
        defer { second.close() }
        secondModel.seedNativeMetadataIfNeeded()
        await second.open(viewModel: secondModel, isOffline: false, canUpdate: true)
        guard case .native = second.route else { return XCTFail("expected a native session") }

        second.updateTitle("Renamed In The Second", viewModel: secondModel)
        second.flushPendingSave()
        await waitUntil { server.titles == ["Renamed In The Second"] }
        XCTAssertFalse(secondModel.hasPendingNativeTitleEdit)
    }

    func testNativeTitleAndBodyEditSaveTogether() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Lead ")
        await session.settle()
        open.updateTitle("Combined Title", viewModel: env.model)
        open.flushPendingSave()

        await waitUntil { !server.patchedUpdates.isEmpty && server.titles.contains("Combined Title") }
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.documentID)) }
    }

    func testOfflineBodyEditWithNoCachedBodyPreservesWebRename() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Original Title"
        server.install()
        _ = try seedReplica(env, typed: nil)
        // Ensure no content cache exists, so the offline edit has a nil baseline.
        env.model.contentCache.remove(documentID: env.documentID)
        env.model.title = "Stale List Title"

        let open = NativeEditorOpen()
        defer { open.close() }
        await open.open(viewModel: env.model, isOffline: true, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Offline ")
        await session.settle()
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }
        let draft = try XCTUnwrap(env.model.saveCoordinator.storedDraft(documentID: env.documentID))
        XCTAssertNil(draft.baseline, "no cached copy means a nil baseline")
        XCTAssertEqual(draft.hasPendingTitleEdit, false)

        // Meanwhile on the web, the page was renamed (within the clock tolerance window).
        let nowISO = ISO8601DateFormatter().string(from: Date())
        server.serverTitle = "Web Renamed Title"
        server.serverUpdatedAt = nowISO
        server.serverContent = "First paragraph."
        server.isOffline = false

        await env.model.saveCoordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.documentID)) }
        XCTAssertNil(env.model.syncConflict)
        XCTAssertEqual(server.patchedUpdates.count, 1)
        XCTAssertTrue(server.titles.isEmpty, "an offline body edit with no cached copy must not overwrite a web rename")
        XCTAssertEqual(env.model.saveCoordinator.knownServerTitle(documentID: env.documentID), "Web Renamed Title")
        XCTAssertEqual(env.model.contentCache.content(for: env.documentID)?.title, "Web Renamed Title")
    }

    func testOfflineRenameStaysStickyAcrossBodyOnlyEditAndRelaunch() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Original Title"
        server.install()
        let open = NativeEditorOpen()
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        // 1. Rename offline and flush.
        server.isOffline = true
        open.updateTitle("Renamed Offline", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }
        XCTAssertEqual(env.model.saveCoordinator.storedDraft(documentID: env.documentID)?.hasPendingTitleEdit, true)

        // 2. Make a later body-only edit offline and flush: the rename must stay sticky.
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("After rename ")
        await session.settle()
        open.flushPendingSave()
        await waitUntil {
            self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID))
                && env.model.saveCoordinator.storedDraft(documentID: env.documentID)?.markdown.contains("After rename")
                    == true
        }
        let draft = try XCTUnwrap(env.model.saveCoordinator.storedDraft(documentID: env.documentID))
        XCTAssertEqual(draft.title, "Renamed Offline")
        XCTAssertEqual(draft.hasPendingTitleEdit, true)
        open.close()

        // 3. Relaunch and reconnect: both body and rename must reach the server.
        let relaunched = env.relaunch()
        server.isOffline = false
        await relaunched.saveCoordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(relaunched.saveCoordinator.state(for: env.documentID)) }
        XCTAssertEqual(server.patchedUpdates.count, 1)
        XCTAssertEqual(server.titles, ["Renamed Offline"])
    }

    func testRenamingBackOfflineAfterALandedRenameReachesTheServer() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Original Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native = open.route else { return XCTFail("expected a native session") }
        let coordinator = env.model.saveCoordinator
        // Until the page's text has arrived, a changed server copy rightly asks.
        await waitUntil { env.model.contentCache.content(for: env.documentID)?.markdown == "First paragraph." }

        open.updateTitle("Renamed", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { server.titles == ["Renamed"] && self.isSaved(coordinator.state(for: env.documentID)) }
        server.serverTitle = "Renamed"
        server.serverUpdatedAt = ISO8601DateFormatter().string(from: Date())

        server.isOffline = true
        open.updateTitle("Original Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(coordinator.state(for: env.documentID)) }
        server.isOffline = false
        await coordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(coordinator.state(for: env.documentID)) }

        XCTAssertNil(env.model.syncConflict)
        XCTAssertEqual(server.titles, ["Renamed", "Original Title"])
    }

    func testRenamingBackAfterATextEditOnTopOfALandedRenameReachesTheServer() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Original Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
        let coordinator = env.model.saveCoordinator
        // Until the page's text has arrived, a changed server copy rightly asks.
        await waitUntil { env.model.contentCache.content(for: env.documentID)?.markdown == "First paragraph." }

        open.updateTitle("Renamed", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { server.titles == ["Renamed"] && self.isSaved(coordinator.state(for: env.documentID)) }
        server.serverTitle = "Renamed"
        server.serverUpdatedAt = ISO8601DateFormatter().string(from: Date())

        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Offline ")
        await session.settle()
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(coordinator.state(for: env.documentID)) }
        open.updateTitle("Original Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(coordinator.state(for: env.documentID)) }
        server.isOffline = false
        await coordinator.syncPendingDrafts()
        await waitUntil { self.isSaved(coordinator.state(for: env.documentID)) }

        XCTAssertNil(env.model.syncConflict)
        XCTAssertEqual(server.titles, ["Renamed", "Original Title"])
    }

    func testAWaitingDraftWithNoTitleNeverBlanksThePagesTitle() throws {
        let env = makeEnvironment(serverOrigin: "https://docs.example.org")
        defer { env.clean() }
        let scope = try seedReplica(env, typed: "Offline ")
        let store = env.model.saveCoordinator.replicaStore
        let restored = try XCTUnwrap(store.restore(for: scope))
        env.drafts.save(
            PendingDraft(
                documentID: env.documentID, title: "", markdown: "Offline First paragraph.\n", updatedAt: Date(),
                replica: ReplicaDraftReference(manifest: restored.manifest, markdown: "Offline First paragraph.\n"),
                ownerUserID: owner, serverOrigin: "https://docs.example.org", hasPendingTitleEdit: false))
        let model = env.relaunch()
        let title = model.title
        XCTAssertFalse(title.isEmpty)

        model.seedNativeMetadataIfNeeded()

        XCTAssertEqual(model.title, title)
    }

    func testRenameDuringInFlightBodySaveIsNotMarkedConfirmedAndSendsTitle() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Original Title"
        let patchGate = MockURLProtocol.ResponseGate()
        defer { patchGate.open() }
        server.patchGate = patchGate
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        // Start a body-only save and hold its ydoc PATCH in flight.
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Body ")
        await session.settle()
        open.flushPendingSave()
        await waitUntil { server.patchedUpdates.count == 1 && MockURLProtocol.deferredDeliveryCount == 1 }

        // Rename while the body-only save is in flight and flush it into the queued slot.
        open.updateTitle("Renamed Mid-Flight", viewModel: env.model)
        open.flushPendingSave()

        // Release the body save; the queued rename must follow and PATCH the title.
        server.patchGate = nil
        patchGate.open()
        await waitUntil { server.titles == ["Renamed Mid-Flight"] }
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.documentID)) }
        XCTAssertEqual(server.patchedUpdates.count, 1, "already-acked body bytes must not be re-sent")
        XCTAssertNil(env.model.saveCoordinator.storedDraft(documentID: env.documentID))
    }

    func testTextChangedOnBothSidesIsSentAndToldOnceWithoutAsking() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
        let coordinator = env.model.saveCoordinator

        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        open.flushPendingSave()
        await waitUntil { server.patchedUpdates.count == 1 }
        await waitUntil { self.isSaved(coordinator.state(for: env.documentID)) }
        XCTAssertFalse(coordinator.hasMergedNotice(documentID: env.documentID), "an ordinary save says nothing")

        server.isOffline = true
        session.textView.insertText("again ")
        await session.settle()
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(coordinator.state(for: env.documentID)) }

        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverContent = "Remote edit"
        await coordinator.syncPendingDrafts()
        XCTAssertFalse(coordinator.hasMergedNotice(documentID: env.documentID), "nothing was combined while offline")

        server.isOffline = false
        await coordinator.syncPendingDrafts()
        XCTAssertNil(env.model.syncConflict)
        await waitUntil { self.isSaved(coordinator.state(for: env.documentID)) }
        XCTAssertEqual(server.patchedUpdates.count, 2)
        XCTAssertTrue(text(session, block: 0).hasPrefix("Local "))
        XCTAssertTrue(coordinator.hasMergedNotice(documentID: env.documentID))

        // The page on screen takes the notice and fetches the other text.
        let remote = YDoc(clientID: 9)
        defer { remote.destroy() }
        try remote.applyUpdate(YUpdateDecoder.decode(seedState()), origin: .remote)
        _ = try BlockNoteWriter(doc: remote).replaceText(block: Self.firstID, range: 0..<0, with: "Remote ")
        server.mutableState = try YStateEncoder.encodeStateAsUpdate(remote)
        let window = try showShell(env, open: open)
        defer { window.isHidden = true }
        await waitUntil { !coordinator.hasMergedNotice(documentID: env.documentID) }
        await waitUntil { self.text(session, block: 0).contains("Remote ") }
        XCTAssertTrue(text(session, block: 0).contains("Local "), "both edits are on the page")
    }

    func testNativeConflictKeepMineAdvancesBaselineAndPushesLocalTitleAndBody() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        // Produce a queued offline body + title edit against the 2026-11-07 baseline.
        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        open.updateTitle("Local Conflict Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }

        // Server advances remotely before our sync runs.
        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverTitle = "Remote Conflict Title"
        server.serverContent = "Remote edit"
        server.isOffline = false

        await env.model.saveCoordinator.syncPendingDrafts()
        XCTAssertNotNil(env.model.syncConflict)
        XCTAssertTrue(server.patchedUpdates.isEmpty, "conflict hold must prevent overwriting the server")

        open.resolveConflictKeepingMine(viewModel: env.model)
        XCTAssertNil(env.model.syncConflict)
        await waitUntil { !server.patchedUpdates.isEmpty && server.titles.contains("Local Conflict Title") }
        await waitUntil { self.isSaved(env.model.saveCoordinator.state(for: env.documentID)) }
        XCTAssertTrue(text(session, block: 0).hasPrefix("Local "))
        XCTAssertEqual(env.model.title, "Local Conflict Title")
    }

    func testNativeConflictKeepServerFailureKeepsReplicaAndConflictIntact() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        open.updateTitle("Local Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }

        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverTitle = "Remote Title"
        server.serverContent = "Remote edit"
        server.isOffline = false
        await env.model.saveCoordinator.syncPendingDrafts()
        XCTAssertNotNil(env.model.syncConflict)

        server.isOffline = true
        await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)

        XCTAssertNotNil(env.model.syncConflict, "failed server fetch must preserve the conflict")
        XCTAssertNotNil(
            env.model.saveCoordinator.storedDraft(documentID: env.documentID), "draft stays intact on failure")
        XCTAssertEqual(env.model.title, "Local Title")
    }

    func testNativeConflictKeepServerKeepsTheReplicaWhenTheFetchedStateIsUndecodable() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        open.updateTitle("Local Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }

        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverTitle = "Remote Title"
        server.serverContent = "Remote edit"
        server.isOffline = false
        await env.model.saveCoordinator.syncPendingDrafts()
        XCTAssertNotNil(env.model.syncConflict)

        let scope = try XCTUnwrap(env.model.saveCoordinator.nativeOwnership(documentID: env.documentID).scope)
        let revision = try XCTUnwrap(try env.replicaStore.manifest(for: scope)?.revision)
        // A 200 whose bytes cannot be decoded: the fetch succeeds, the install cannot.
        server.mutableState = Data([0xff])
        await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)

        XCTAssertNotNil(env.model.syncConflict, "an uninstallable state must keep the conflict")
        XCTAssertNotNil(
            env.model.saveCoordinator.storedDraft(documentID: env.documentID),
            "an uninstallable state must keep the draft")
        XCTAssertNotNil(try env.replicaStore.restore(for: scope), "an uninstallable state must keep the replica")
        XCTAssertEqual(try env.replicaStore.manifest(for: scope)?.revision, revision)
        XCTAssertEqual(
            env.model.saveCoordinator.nativeOwnership(documentID: env.documentID), .owned(scope))
        XCTAssertNotNil(env.model.errorKey, "the editor must report the uninstallable server state")
        guard case .native = open.route else { return XCTFail("the open session must stay mounted") }
        XCTAssertEqual(env.model.title, "Local Title")
    }

    func testNativeConflictKeepServerDiscardsReplicaAndReopensOnServerState() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        open.updateTitle("Local Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }

        let serverBlocks = [
            BlockNoteBlock(node: "paragraph", props: [], runs: [InlineRun("Server won.")], id: Self.firstID)
        ]
        server.mutableState = BlockNoteYjs.encode(serverBlocks, clientID: Self.seedClientID)
        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverTitle = "Server Won Title"
        server.serverContent = "Server won."
        server.isOffline = false
        await env.model.saveCoordinator.syncPendingDrafts()
        XCTAssertNotNil(env.model.syncConflict)

        await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)

        XCTAssertNil(env.model.syncConflict)
        XCTAssertNil(env.model.saveCoordinator.storedDraft(documentID: env.documentID))
        guard case .native(let reopened) = open.route else { return XCTFail("expected reopened native session") }
        XCTAssertEqual(text(reopened, block: 0), "Server won.")
        XCTAssertEqual(env.model.title, "Server Won Title")
    }

    /// Keep-server with a collaboration-route 404/403 Django confirms is still "the page is gone":
    /// the page becomes unavailable and its caches are purged, as before.
    func testNativeConflictKeepServerConfirmedRefusalBecomesUnavailable() async throws {
        for status in [404, 403] {
            let env = makeEnvironment(autosaveInterval: .seconds(30))
            defer { env.clean() }
            let server = ServerStub(owner: owner, state: seedState())
            server.serverTitle = "Base Title"
            server.install()
            let open = NativeEditorOpen()
            defer { open.close() }
            guard await seedConflict(env, server: server, open: open) != nil else {
                return XCTFail("\(status): expected a native session with a conflict")
            }
            let cache = DocumentContentCacheStore(directory: env.directory)
            cache.save(
                CachedDocumentContent(
                    documentID: env.documentID, title: "Cached", markdown: "Cached body", syncedAt: Date()))

            server.stateStatus = status
            server.detailStatus = status
            await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)

            XCTAssertTrue(env.model.isUnavailable, "\(status): a confirmed refusal says the page is gone")
            XCTAssertEqual(env.model.errorKey, .editor_unavailable_with_draft, "\(status)")
            XCTAssertNil(env.model.syncConflict, "\(status): the confirmed refusal drops the conflict record")
            XCTAssertNil(cache.content(for: env.documentID), "\(status): the confirmed refusal purges the cache")
            guard case .native = open.route else { return XCTFail("\(status): the session stays mounted") }
        }
    }

    /// Keep-server with a collaboration-route or `formatted-content` 404/403 Django does not confirm
    /// (a 200, an expired session, an HTML or plain-text refusal, a 5xx) is a failed fetch: the
    /// conflict, the local text and the caches stay, and the retryable error is shown.
    func testNativeConflictKeepServerUnconfirmedRefusalKeepsTheConflictAndLocalText() async throws {
        let html = ["Content-Type": "text/html; charset=utf-8"]
        let plainText = ["Content-Type": "text/plain"]
        let json = ["Content-Type": "application/json"]
        let cases:
            [(
                name: String, route: String, status: Int, headers: [String: String], django: Int,
                djangoHeaders: [String: String]
            )] = [
                ("collaboration 404, Django 200", "collaboration", 404, json, 200, json),
                ("collaboration 403, Django 401", "collaboration", 403, json, 401, json),
                ("collaboration 403, Django HTML 403", "collaboration", 403, json, 403, html),
                ("collaboration 404, Django plain-text 404", "collaboration", 404, json, 404, plainText),
                ("collaboration 403, Django 5xx", "collaboration", 403, json, 500, json),
                ("collaboration HTML 403, Django JSON 403", "collaboration", 403, html, 403, json),
                ("collaboration plain-text 404, Django JSON 404", "collaboration", 404, plainText, 404, json),
                ("formatted 404, Django 200", "formatted", 404, json, 200, json),
                ("formatted 403, Django HTML 403", "formatted", 403, json, 403, html),
                ("formatted proxy 403", "formatted", 403, html, 403, json),
                ("formatted plain-text 404", "formatted", 404, plainText, 404, json),
                ("formatted 5xx", "formatted", 500, json, 404, json),
            ]
        for testCase in cases {
            let env = makeEnvironment(autosaveInterval: .seconds(30))
            defer { env.clean() }
            let server = ServerStub(owner: owner, state: seedState())
            server.serverTitle = "Base Title"
            server.install()
            let open = NativeEditorOpen()
            defer { open.close() }
            guard let session = await seedConflict(env, server: server, open: open) else {
                return XCTFail("\(testCase.name): expected a native session with a conflict")
            }
            let scope = try XCTUnwrap(env.model.saveCoordinator.nativeOwnership(documentID: env.documentID).scope)
            let revision = try XCTUnwrap(try env.replicaStore.manifest(for: scope)?.revision)
            let cache = DocumentContentCacheStore(directory: env.directory)
            cache.save(
                CachedDocumentContent(
                    documentID: env.documentID, title: "Cached", markdown: "Cached body", syncedAt: Date()))

            if testCase.route == "collaboration" {
                server.stateStatus = testCase.status
                server.stateHeaders = testCase.headers
            } else {
                server.formattedStatus = testCase.status
                server.formattedHeaders = testCase.headers
            }
            server.detailStatus = testCase.django
            server.detailHeaders = testCase.djangoHeaders

            await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)

            XCTAssertFalse(env.model.isUnavailable, "\(testCase.name): the page is not declared gone")
            XCTAssertEqual(env.model.errorKey, .editor_error_refresh, "\(testCase.name): the retryable error")
            XCTAssertNotNil(env.model.syncConflict, "\(testCase.name): the conflict stays")
            XCTAssertNotNil(
                env.model.saveCoordinator.storedDraft(documentID: env.documentID),
                "\(testCase.name): the local draft stays")
            XCTAssertNotNil(try env.replicaStore.restore(for: scope), "\(testCase.name): the replica stays")
            XCTAssertEqual(try env.replicaStore.manifest(for: scope)?.revision, revision, testCase.name)
            XCTAssertNotNil(cache.content(for: env.documentID), "\(testCase.name): the cache stays")
            guard case .native = open.route else {
                return XCTFail("\(testCase.name): the session stays mounted")
            }
            XCTAssertTrue(text(session, block: 0).hasPrefix("Local "), "\(testCase.name): the local text stays")
            XCTAssertEqual(env.model.title, "Local Title", testCase.name)
        }
    }

    /// A refusal answered while the sign-in is being handed over may be another login's: nothing
    /// changes — no purge, no unavailable state, no error.
    func testNativeConflictKeepServerRefusalDuringASignInHandoverChangesNothing() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let clock = SignInGenerationClock()
        env.model.saveCoordinator.signInIsCurrent = { clock.isCurrent() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        guard let session = await seedConflict(env, server: server, open: open) else {
            return XCTFail("expected a native session with a conflict")
        }
        let scope = try XCTUnwrap(env.model.saveCoordinator.nativeOwnership(documentID: env.documentID).scope)
        let revision = try XCTUnwrap(try env.replicaStore.manifest(for: scope)?.revision)
        let cache = DocumentContentCacheStore(directory: env.directory)
        cache.save(
            CachedDocumentContent(
                documentID: env.documentID, title: "Cached", markdown: "Cached body", syncedAt: Date()))

        let gate = MockURLProtocol.ResponseGate()
        server.stateGate = gate
        server.stateStatus = 403
        server.detailStatus = 403
        let resolving = Task {
            await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)
        }
        // The gated refusal is registered (not merely recorded) before the handover starts.
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        // Another login's cookies are on the way while this refusal is answered.
        clock.beginSwitch()
        gate.open()
        await resolving.value

        XCTAssertFalse(env.model.isUnavailable, "a handover changes nothing")
        XCTAssertNil(env.model.errorKey, "a handover changes nothing")
        XCTAssertNotNil(env.model.syncConflict, "the conflict stays")
        XCTAssertNotNil(env.model.saveCoordinator.storedDraft(documentID: env.documentID), "the draft stays")
        XCTAssertNotNil(try env.replicaStore.restore(for: scope), "the replica stays")
        XCTAssertEqual(try env.replicaStore.manifest(for: scope)?.revision, revision)
        XCTAssertNotNil(cache.content(for: env.documentID), "the cache stays")
        guard case .native = open.route else { return XCTFail("the session stays mounted") }
        XCTAssertTrue(text(session, block: 0).hasPrefix("Local "), "the local text stays")
        XCTAssertEqual(env.model.title, "Local Title")
    }

    /// A handover that starts after the collaboration 403 has arrived but while Django is being
    /// asked changes nothing either: the unconfirmed answer is not a failed fetch.
    func testNativeConflictKeepServerHandoverDuringTheDjangoCheckChangesNothing() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let clock = SignInGenerationClock()
        env.model.saveCoordinator.signInIsCurrent = { clock.isCurrent() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        guard let session = await seedConflict(env, server: server, open: open) else {
            return XCTFail("expected a native session with a conflict")
        }
        let scope = try XCTUnwrap(env.model.saveCoordinator.nativeOwnership(documentID: env.documentID).scope)
        let revision = try XCTUnwrap(try env.replicaStore.manifest(for: scope)?.revision)
        let cache = DocumentContentCacheStore(directory: env.directory)
        cache.save(
            CachedDocumentContent(
                documentID: env.documentID, title: "Cached", markdown: "Cached body", syncedAt: Date()))

        let gate = MockURLProtocol.ResponseGate()
        server.detailGate = gate
        server.stateStatus = 403
        server.detailStatus = 403
        let resolving = Task {
            await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)
        }
        // The collaboration 403 has arrived and both detail reads (the ability probe and Django's
        // confirmation) are held: the handover starts before Django answers.
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 2 }
        clock.beginSwitch()
        gate.open()
        await resolving.value

        XCTAssertFalse(env.model.isUnavailable, "a handover changes nothing")
        XCTAssertNil(env.model.errorKey, "a handover changes nothing")
        XCTAssertNotNil(env.model.syncConflict, "the conflict stays")
        XCTAssertNotNil(env.model.saveCoordinator.storedDraft(documentID: env.documentID), "the draft stays")
        XCTAssertNotNil(try env.replicaStore.restore(for: scope), "the replica stays")
        XCTAssertEqual(try env.replicaStore.manifest(for: scope)?.revision, revision)
        XCTAssertNotNil(cache.content(for: env.documentID), "the cache stays")
        guard case .native = open.route else { return XCTFail("the session stays mounted") }
        XCTAssertTrue(text(session, block: 0).hasPrefix("Local "), "the local text stays")
        XCTAssertEqual(env.model.title, "Local Title")
    }

    func testAccountBDoesNotSeeOrActOnAccountANativeConflictOrUnsavedIndicator() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Account A ")
        await session.settle()
        open.updateTitle("Account A Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }

        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverTitle = "Remote Title"
        server.serverContent = "Remote edit"
        server.isOffline = false
        await env.model.saveCoordinator.syncPendingDrafts()
        XCTAssertNotNil(env.model.saveCoordinator.conflict(for: env.documentID))
        let aScope = try XCTUnwrap(env.model.saveCoordinator.nativeOwnership(documentID: env.documentID).scope)
        open.close()

        // Account B signs in on the same device and opens the preserved-unavailable document.
        let accountB = UUID()
        SignedInUserStore(userDefaults: env.defaults).remember(accountB)
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .preservedUnavailable = open.route else { return XCTFail("expected .preservedUnavailable") }

        XCTAssertNil(
            env.model.visibleNativeSyncConflict,
            "Account B must not see Account A's native sync conflict banner or sheet")
        XCTAssertFalse(
            env.model.isNativeLocalContentUnsaved(sessionHasPendingSave: false),
            "Account B must not see Account A's unsaved local content status")

        // Attempting Keep server (from UI helper or directly on coordinator) must leave Account A's work intact.
        await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)
        XCTAssertFalse(env.model.saveCoordinator.resolveConflictKeepingServer(documentID: env.documentID))

        XCTAssertNil(env.model.saveCoordinator.conflict(for: env.documentID), "A's hold is not shown to B")
        XCTAssertNil(env.model.saveCoordinator.storedDraft(documentID: env.documentID), "never shown to B")
        let preservedDraft = try XCTUnwrap(
            PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://docs.example.org")
                .allDraftsOfEveryAccount().first {
                    $0.documentID == env.documentID
                })
        XCTAssertNotNil(preservedDraft.conflictServerUpdatedAt)
        XCTAssertNotNil(try env.replicaStore.restore(for: aScope))
        XCTAssertEqual(
            env.model.saveCoordinator.nativeOwnership(documentID: env.documentID),
            .owned(aScope))
    }

    func testNativeConflictKeepServerAbortsAndReportsWhenReplicaRemovalFails() async throws {
        let env = makeEnvironment(autosaveInterval: .seconds(30))
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.serverTitle = "Base Title"
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }

        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        open.updateTitle("Local Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }

        let serverBlocks = [
            BlockNoteBlock(node: "paragraph", props: [], runs: [InlineRun("Server won.")], id: Self.firstID)
        ]
        server.mutableState = BlockNoteYjs.encode(serverBlocks, clientID: Self.seedClientID)
        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverTitle = "Server Won Title"
        server.serverContent = "Server won."
        server.isOffline = false
        await env.model.saveCoordinator.syncPendingDrafts()
        XCTAssertNotNil(env.model.syncConflict)

        let scope = try XCTUnwrap(env.model.saveCoordinator.nativeOwnership(documentID: env.documentID).scope)
        let replicaDir = env.directory.appendingPathComponent("ReplicaDrafts")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: replicaDir.path)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: replicaDir.path)
        }

        await open.resolveConflictKeepingServer(viewModel: env.model, isOffline: false, canUpdate: true)

        XCTAssertNotNil(
            env.model.syncConflict,
            "failed replica removal must abort Keep Server and keep the conflict record")
        XCTAssertNotNil(
            env.model.saveCoordinator.storedDraft(documentID: env.documentID),
            "failed replica removal must keep PendingDraft intact")
        XCTAssertNotNil(try env.replicaStore.restore(for: scope), "replica files must remain intact")
        XCTAssertEqual(env.model.title, "Local Title", "failed Keep Server must not install server metadata")
        if case .failed = env.model.saveCoordinator.state(for: env.documentID) {
            XCTAssertFalse(env.model.saveCoordinator.failureOffersRetry(for: env.documentID))
        } else {
            XCTFail("expected coordinator state to report .failed when replica discard failed")
        }
        XCTAssertNotNil(env.model.errorKey, "editor must report replica discard failure to user")
    }

    func testSeedNativeMetadataRequiresNonNilUserAndMatchingReplicaOwner() {
        let env = makeEnvironment()
        defer { env.clean() }
        let cachedDate = Date(timeIntervalSince1970: 1_700_000_000)
        DocumentContentCacheStore(directory: env.directory).save(
            CachedDocumentContent(
                documentID: env.documentID, title: "Cached Title", markdown: "Cached Body",
                syncedAt: cachedDate))

        // Stage a classic (replica == nil) PendingDraft.
        PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://docs.example.org").save(
            PendingDraft(
                documentID: env.documentID, title: "Stale Classic Draft Title", markdown: "Classic",
                updatedAt: Date(), replica: nil))

        // 1. Signed-out (currentUserID == nil): must not match classic draft (nil == nil).
        SignedInUserStore(userDefaults: env.defaults).clear()
        env.model.seedNativeMetadataIfNeeded()
        XCTAssertNotEqual(env.model.title, "Stale Classic Draft Title")
        XCTAssertEqual(env.model.lastSyncedAt, cachedDate)

        // 2. Signed-in user: still must not match classic (replica == nil) draft in native seeding.
        env.model.lastSyncedAt = nil
        SignedInUserStore(userDefaults: env.defaults).remember(owner)
        env.model.seedNativeMetadataIfNeeded()
        XCTAssertNotEqual(env.model.title, "Stale Classic Draft Title")
        XCTAssertEqual(env.model.lastSyncedAt, cachedDate)
    }

    func testNativeShellRegistersOpenEditorAndManagesSubpages() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let childID = UUID()
        let server = ServerStub(owner: owner, state: seedState())
        server.children = [
            [
                "id": childID.uuidString.lowercased(),
                "title": "Existing child",
                "excerpt": NSNull(),
                "abilities": ["update": true],
                "computed_link_reach": "restricted",
                "computed_link_role": NSNull(),
                "created_at": "2026-11-07T10:00:00Z",
                "creator": NSNull(),
                "depth": 2,
                "link_role": "reader",
                "link_reach": "restricted",
                "numchild": 0,
                "path": "00010001",
                "updated_at": "2026-11-07T10:00:00Z",
                "user_role": "owner",
            ]
        ]
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }

        env.model.noteEditorAppeared()
        XCTAssertTrue(env.model.saveCoordinator.hasOpenEditorForTesting(documentID: env.documentID))

        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native = open.route else { return XCTFail("expected a native session") }

        await env.model.loadChildren()
        XCTAssertEqual(env.model.mergedSubpages?.map(\.id), [childID])

        let created = await env.model.addSubpage()
        XCTAssertNotNil(created)
        XCTAssertEqual(env.model.mergedSubpages?.count, 2)
    }

    func testNativeModeHandoffTransitionsEditabilityAndClearsTransientState() async throws {
        let env = makeEnvironment()
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()
        let open = NativeEditorOpen()
        defer { open.close() }

        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return XCTFail("expected a native session") }
        let input = try XCTUnwrap(session.input)

        XCTAssertTrue(session.isWritable)
        session.setEditing(false)
        XCTAssertFalse(session.textView.isEditable, "Reading mode keeps textView non-editable")
        XCTAssertFalse(input.canEditForTextDrop)
        XCTAssertTrue(input.canToggleCheckbox)

        session.setEditing(true)
        XCTAssertTrue(session.textView.isEditable)
        XCTAssertTrue(input.canEditForTextDrop)
        XCTAssertTrue(input.canFormat)

        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.textView.insertText("/")
        _ = await session.settle()
        XCTAssertEqual(input.slashMenuQuery, "")

        session.setEditing(false)
        XCTAssertFalse(session.textView.isEditable)
        XCTAssertFalse(input.canEditForTextDrop)
        XCTAssertNil(input.slashMenuQuery)
        XCTAssertNil(input.activeInlineTrigger)
        XCTAssertTrue(input.activeMarks.isEmpty)

        session.setExpectedWritable(false)
        XCTAssertFalse(session.isWritable)
        XCTAssertFalse(input.canToggleCheckbox)
        session.setEditing(true)
        XCTAssertFalse(session.textView.isEditable)
    }

    func testNativeNewDocumentEntryConsumesFocusOnceAndClearsOnExit() {
        let env = makeEnvironment()
        defer { env.clean() }
        let intent = NewDocumentEntryIntent()
        let model = EditorViewModel(
            client: env.model.client, documentID: env.documentID, title: "Untitled",
            saveCoordinator: env.model.saveCoordinator, entryIntent: intent,
            signedInUser: SignedInUserStore(userDefaults: env.defaults),
            contentCache: DocumentContentCacheStore(directory: env.directory),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            availability: OnlineAvailability(userDefaults: env.defaults))

        XCTAssertFalse(model.consumeNativeNewDocumentEntryIfNeeded(canEdit: false))
        XCTAssertTrue(model.consumeNativeNewDocumentEntryIfNeeded(canEdit: true))
        XCTAssertFalse(model.consumeNativeInitialTitleFocus(isEditing: false, canEdit: true))
        XCTAssertTrue(model.consumeNativeInitialTitleFocus(isEditing: true, canEdit: true))
        XCTAssertFalse(model.consumeNativeInitialTitleFocus(isEditing: true, canEdit: true))

        let secondIntent = NewDocumentEntryIntent()
        let secondModel = EditorViewModel(
            client: env.model.client, documentID: env.documentID, title: "Untitled",
            saveCoordinator: env.model.saveCoordinator, entryIntent: secondIntent,
            signedInUser: SignedInUserStore(userDefaults: env.defaults),
            contentCache: DocumentContentCacheStore(directory: env.directory),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            availability: OnlineAvailability(userDefaults: env.defaults))
        XCTAssertTrue(secondModel.consumeNativeNewDocumentEntryIfNeeded(canEdit: true))
        secondModel.clearNativeInitialTitleFocus()
        XCTAssertFalse(secondModel.consumeNativeInitialTitleFocus(isEditing: true, canEdit: true))
    }

    // MARK: - R3-3 Checkpointed create classic fallback & scoping

    func testHasCheckpointedCreateScopesToSignedInOwnerAndServerOrigin() async throws {
        let env = makeEnvironment(serverOrigin: "https://docs.example.org")
        defer { env.clean() }
        let server = ServerStub(owner: owner, state: seedState())
        server.install()

        let local = env.model.saveCoordinator.createLocalDocument(
            title: "Account A doc", parentID: nil, ownerUserID: owner)
        var record = try XCTUnwrap(env.creates.create(for: local.id))
        record.syncedServerID = env.documentID
        env.creates.save(record)
        let relaunchedA = env.relaunch()

        XCTAssertTrue(relaunchedA.saveCoordinator.hasCheckpointedCreate(forServerID: env.documentID))

        // Different signed-in user on the same device: A's checkpointed create must not block B.
        let otherUser = UUID(uuidString: "99999999-9999-4999-8999-999999999999")!
        SignedInUserStore(userDefaults: env.defaults).remember(otherUser)
        XCTAssertFalse(relaunchedA.saveCoordinator.hasCheckpointedCreate(forServerID: env.documentID))

        let otherServer = ServerStub(owner: otherUser, state: seedState())
        otherServer.install()
        let otherModel = env.relaunch()
        XCTAssertFalse(
            otherModel.hasWaitingClassicWork,
            "another account must not be locked read-only by Account A's checkpointed create")
        let otherOpen = NativeEditorOpen()
        defer { otherOpen.close() }
        await otherOpen.open(viewModel: otherModel, isOffline: false, canUpdate: true)
        guard case .native(let otherSession) = otherOpen.route else {
            return XCTFail("another account must open the native route")
        }
        XCTAssertNotNil(otherSession.input, "another account must be able to edit")
        XCTAssertNil(otherOpen.editUnavailableReason)

        // Same owner, different server origin: must not match.
        SignedInUserStore(userDefaults: env.defaults).remember(owner)
        let otherOriginClient = DocsAPIClient(
            baseURL: URL(string: "https://other.example.org/api/v1.0/")!,
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let otherOriginCoordinator = DocumentSaveCoordinator(
            client: otherOriginClient,
            draftStore: PendingDraftStore(userDefaults: env.defaults, serverOrigin: "https://other.example.org"),
            replicaStore: env.replicaStore,
            contentCache: DocumentContentCacheStore(directory: env.directory),
            createStore: PendingDocumentCreateStore(userDefaults: env.defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: env.defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: env.defaults, directory: env.directory.appendingPathComponent("attachments")),
            listCache: DocumentCacheStore(userDefaults: env.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: env.defaults),
            serverOrigin: "https://other.example.org",
            backgroundTasks: .noop, sleep: neverSleep)
        XCTAssertFalse(otherOriginCoordinator.hasCheckpointedCreate(forServerID: env.documentID))
    }

    // MARK: - Fixture

    private func manifestURL(_ env: Environment, _ scope: ReplicaScope) throws -> URL {
        env.replicaDirectory.appendingPathComponent(try scope.directoryName()).appendingPathComponent("manifest.json")
    }

    /// Another account's folder for the same document, written past the marker
    /// (which refuses a second owner): what a lost marker can leave behind.
    @discardableResult
    private func seedForeignReplica(_ env: Environment, typed: Bool) throws -> ReplicaScope {
        let scope = ReplicaScope(
            serverOrigin: env.model.client.serverOrigin, ownerUserID: UUID(), org: "docs",
            documentID: env.model.documentID)
        let store = ReplicaStore(directory: env.replicaDirectory)
        let checkpoint = seedState()
        _ = try store.create(for: scope, checkpoint: checkpoint)
        guard typed else { return scope }
        let doc = YDoc(clientID: 3)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(checkpoint), origin: .remote)
        let update = try BlockNoteWriter(doc: doc).replaceText(block: Self.firstID, range: 0..<0, with: "y")
        try ReplicaSaveAdapter(store: store, scope: scope).record(
            NativeEditCommand(id: UUID(), baseRevision: 0, blockID: Self.firstID, range: 0..<0, replacement: "y"),
            update: update)
        return scope
    }

    /// Opens the environment's document, queues an offline edit and lets the server advance, so a
    /// conflict is recorded. Nil when the document did not open natively.
    private func seedConflict(
        _ env: Environment, server: ServerStub, open: NativeEditorOpen
    ) async -> NativeEditorSession? {
        env.model.seedNativeMetadataIfNeeded()
        await open.open(viewModel: env.model, isOffline: false, canUpdate: true)
        guard case .native(let session) = open.route else { return nil }
        server.isOffline = true
        session.textView.selectedRange = NSRange(location: 0, length: 0)
        session.input?.textViewDidChangeSelection(session.textView)
        session.textView.insertText("Local ")
        await session.settle()
        open.updateTitle("Local Title", viewModel: env.model)
        open.flushPendingSave()
        await waitUntil { self.isPendingSync(env.model.saveCoordinator.state(for: env.documentID)) }
        server.serverUpdatedAt = "2026-11-08T12:00:00Z"
        server.serverTitle = "Remote Title"
        server.serverContent = "Remote edit"
        server.isOffline = false
        await env.model.saveCoordinator.syncPendingDrafts()
        XCTAssertNotNil(env.model.syncConflict)
        return session
    }

    private func text(_ session: NativeEditorSession, block: Int) -> String {
        session.surface.blocks[block].runs.map(\.text).joined()
    }

    private func updateCount(_ socket: FakeWebSocket) -> Int {
        socket.sentFrames.filter { frame in
            frame.first == 0 && (try? SyncMessage(decodingPayload: Data(frame.dropFirst())))?.step == .update
        }.count
    }

    private func showShell(_ env: Environment, open: NativeEditorOpen) throws -> UIWindow {
        let loc = LocalizationStore(userDefaults: env.defaults)
        loc.language = .english
        let documentID = env.documentID
        let shell = NativeDocumentShellView(
            route: open.route, nativeOpen: open, viewModel: env.model, reach: .restricted,
            serverOrigin: "https://docs.example.org", childrenCache: env.model.childrenCache, linkRole: nil,
            initialIsFavorite: false, pinRow: nil, isOffline: false, onDeleted: nil, onOpenDocument: nil,
            onCreatedDocument: nil,
            makeInlinePickerSource: {
                NativeInlinePickerSource(
                    canInsertPageLink: { false }, pageLinkCandidates: { [] }, excludedDocumentID: documentID,
                    onRecordDocumentTitle: { _, _ in }, canMention: { false }, mentionState: { .idle },
                    requestMentions: { _ in })
            },
            onReopenAfterUndo: {}, copyTextToPasteboard: { _ in })
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(
            rootView: NavigationStack { shell }
                .environment(loc)
                .environment(AppearanceStore(userDefaults: env.defaults))
                .environment(ThemeStore(userDefaults: env.defaults))
                .environment(AttachmentLoader.inert()))
        window.isHidden = false
        return window
    }

    private func seedState() -> Data { BlockNoteYjs.encode(Self.seedBlocks(), clientID: Self.seedClientID) }

    private func isSaved(_ state: DocumentSaveCoordinator.DocSaveState) -> Bool {
        if case .saved = state { return true }
        return false
    }

    private func isPendingSync(_ state: DocumentSaveCoordinator.DocSaveState) -> Bool {
        if case .pendingSync = state { return true }
        return false
    }

    /// A durable replica for the environment's document, optionally with one
    /// journaled local edit that was never handed to the coordinator.
    @discardableResult
    private func seedReplica(_ env: Environment, typed: String?) throws -> ReplicaScope {
        let scope = ReplicaScope(
            serverOrigin: env.model.client.serverOrigin, ownerUserID: owner, org: "docs",
            documentID: env.model.documentID)
        let checkpoint = seedState()
        _ = try env.replicaStore.create(for: scope, checkpoint: checkpoint)
        guard let typed else { return scope }
        let doc = YDoc(clientID: 2)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(checkpoint), origin: .remote)
        let update = try BlockNoteWriter(doc: doc).replaceText(block: Self.firstID, range: 0..<0, with: typed)
        try ReplicaSaveAdapter(store: env.replicaStore, scope: scope).record(
            NativeEditCommand(id: UUID(), baseRevision: 0, blockID: Self.firstID, range: 0..<0, replacement: typed),
            update: update)
        return scope
    }

    private struct Environment {
        let model: EditorViewModel
        let defaults: UserDefaults
        let suite: String
        let directory: URL
        let ownership: ReplicaOwnershipStore
        let replicaStore: ReplicaStore
        let drafts: PendingDraftStore
        let creates: PendingDocumentCreateStore
        let documentID: UUID
        let makeModel: @MainActor () -> EditorViewModel
        var replicaDirectory: URL { directory.appendingPathComponent("ReplicaDrafts") }
        /// A new process: fresh coordinator and view model over the same disk.
        @MainActor func relaunch() -> EditorViewModel { makeModel() }
        func clean() {
            MockURLProtocol.reset()
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private func makeEnvironment(
        autosaveInterval: Duration = .seconds(10),
        serverOrigin: String = ""
    ) -> Environment {
        MockURLProtocol.reset()
        let suite = "NativeEditorActivationTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
        let documentID = UUID()
        SignedInUserStore(userDefaults: defaults).remember(owner)
        let makeModel: @MainActor () -> EditorViewModel = {
            let client = DocsAPIClient(
                baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
                cookieProvider: { [] })
            let content = DocumentContentCacheStore(directory: directory)
            let children = DocumentChildrenCacheStore(userDefaults: defaults)
            let replicaStore = ReplicaStore(
                directory: directory.appendingPathComponent("ReplicaDrafts"),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults))
            let coordinator = DocumentSaveCoordinator(
                client: client,
                draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org"),
                replicaStore: replicaStore,
                contentCache: content, createStore: PendingDocumentCreateStore(userDefaults: defaults),
                deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
                attachmentStore: PendingAttachmentStore(
                    userDefaults: defaults, directory: directory.appendingPathComponent("attachments")),
                listCache: DocumentCacheStore(userDefaults: defaults), childrenCache: children,
                serverOrigin: serverOrigin, backgroundTasks: .noop, sleep: neverSleep)
            return EditorViewModel(
                client: client, documentID: documentID, title: "List title", saveCoordinator: coordinator,
                signedInUser: SignedInUserStore(userDefaults: defaults), contentCache: content,
                childrenCache: children, listCache: DocumentCacheStore(userDefaults: defaults),
                autosaveInterval: autosaveInterval,
                availability: OnlineAvailability(userDefaults: defaults))
        }
        let model = makeModel()
        let ownership = ReplicaOwnershipStore(userDefaults: defaults)
        return Environment(
            model: model, defaults: defaults, suite: suite, directory: directory, ownership: ownership,
            replicaStore: model.saveCoordinator.replicaStore,
            drafts: PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example.org"),
            creates: PendingDocumentCreateStore(userDefaults: defaults),
            documentID: documentID, makeModel: makeModel)
    }

    /// Q2a: When `SignedInUserStore` has no signed-in user (`userID == nil`),
    /// `hasCheckpointedCreate(forServerID:)` must fail closed (`true`) so pre-migration
    /// editing cannot treat `serverID` as clean or open an editable replica.
    func testHasCheckpointedCreateFailsClosedWhenSignedInUserUnknown() {
        let env = makeEnvironment(serverOrigin: "https://docs.example.org")
        defer { env.clean() }

        let localDoc = env.model.saveCoordinator.createLocalDocument(
            title: "Checkpointed Local", parentID: nil, ownerUserID: owner)
        var record = env.creates.create(for: localDoc.id)!
        record.syncedServerID = env.documentID
        env.creates.save(record)

        SignedInUserStore(userDefaults: env.defaults).clear()
        let relaunched = env.relaunch()

        XCTAssertTrue(
            relaunched.saveCoordinator.hasCheckpointedCreate(forServerID: env.documentID),
            "hasCheckpointedCreate must fail closed when signedInUser.userID is nil")
    }

    /// Q2b: `clearNativeOwnership(scope:)` must refuse to clear ownership while ANY account has a
    /// checkpointed create for `scope.documentID` (`anyCheckpointedRecord == nil`), and must also
    /// require the signed-in user to match `scope.ownerUserID`.
    func testClearNativeOwnershipRequiresNoAnyCheckpointedCreateAndMatchingOwner() {
        let env = makeEnvironment(serverOrigin: "https://docs.example.org")
        defer { env.clean() }

        let foreignOwner = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let origin = env.model.client.serverOrigin
        let scopeA = ReplicaScope(serverOrigin: origin, ownerUserID: owner, org: "docs", documentID: env.documentID)
        XCTAssertTrue(env.ownership.mark(scopeA))

        // Foreign account holds a checkpointed create for the same serverID while `owner` is signed in.
        let foreignLocal = env.model.saveCoordinator.createLocalDocument(
            title: "Foreign Checkpointed", parentID: nil, ownerUserID: foreignOwner)
        var record = env.creates.create(for: foreignLocal.id)!
        record.syncedServerID = env.documentID
        env.creates.save(record)
        let relaunched = env.relaunch()

        XCTAssertFalse(
            relaunched.saveCoordinator.clearNativeOwnership(scope: scopeA),
            "clearNativeOwnership must refuse when another account holds a checkpointed create for serverID")
        XCTAssertEqual(
            env.ownership.owner(documentID: env.documentID, serverOrigin: origin), .owned(scopeA))

        // Once the checkpointed create clears, `clearNativeOwnership` still rejects mismatched owner scopes.
        env.creates.remove(localID: foreignLocal.id)
        let relaunchedAfterClear = env.relaunch()
        let foreignScope = ReplicaScope(
            serverOrigin: origin, ownerUserID: foreignOwner, org: "docs", documentID: UUID())
        XCTAssertTrue(env.ownership.mark(foreignScope))
        XCTAssertFalse(
            relaunchedAfterClear.saveCoordinator.clearNativeOwnership(scope: foreignScope),
            "clearNativeOwnership must refuse when signed-in user does not own scope")
        XCTAssertEqual(
            env.ownership.owner(documentID: foreignScope.documentID, serverOrigin: origin), .owned(foreignScope))
    }
}

/// A Docs 6 server: config, raw state, formatted export, `/users/me/`, the
/// collaboration PATCH and the title PATCH. `isOffline` fails every request.
private final class ServerStub: @unchecked Sendable {
    let log = RequestRecorder()
    private let lock = NSLock()
    private let owner: UUID
    private var _state: Data
    private var _serverTitle = "Fresh server title"
    private var _formattedTitle: String?
    private var _serverContent = "First paragraph."
    private var _serverUpdatedAt = "2026-11-07T10:00:00Z"
    private var _formattedUpdatedAt: String?
    private var _children: [[String: Any]] = []
    private var _isOffline = false
    private var _releaseVersion = "6.0.0"
    private var _collaborationWsUrl: String?
    private var _stateOrg: String?
    private var _refusingOrg: String?
    private var _canUpdate = true
    private var _detailFails = false
    private var _detailStatus = 200
    private var _detailHeaders = ["Content-Type": "application/json"]
    private var _detailID: UUID?
    private var _detailFailure: DetailFailure?
    private var _stateStatus = 200
    private var _stateHeaders = ["Content-Type": "application/json"]
    private var _formattedStatus = 200
    private var _formattedHeaders = ["Content-Type": "application/json"]
    private var _patched: [Data] = []
    private var _titles: [String] = []
    private var _configGate: MockURLProtocol.ResponseGate?
    private var _stateGate: MockURLProtocol.ResponseGate?
    private var _detailGate: MockURLProtocol.ResponseGate?
    private var _contentGate: MockURLProtocol.ResponseGate?
    private var _patchGate: MockURLProtocol.ResponseGate?
    private var _onContentCompletion: (@Sendable () -> Void)?

    init(owner: UUID, state: Data) {
        self.owner = owner
        self._state = state
    }

    var mutableState: Data {
        get { locked { _state } }
        set { locked { _state = newValue } }
    }
    var serverTitle: String {
        get { locked { _serverTitle } }
        set { locked { _serverTitle = newValue } }
    }
    var formattedTitle: String? {
        get { locked { _formattedTitle } }
        set { locked { _formattedTitle = newValue } }
    }
    var serverContent: String {
        get { locked { _serverContent } }
        set { locked { _serverContent = newValue } }
    }
    var serverUpdatedAt: String {
        get { locked { _serverUpdatedAt } }
        set { locked { _serverUpdatedAt = newValue } }
    }
    var formattedUpdatedAt: String? {
        get { locked { _formattedUpdatedAt } }
        set { locked { _formattedUpdatedAt = newValue } }
    }
    /// Holds the config route's answer (the open's stored-settings refresh).
    var configGate: MockURLProtocol.ResponseGate? {
        get { locked { _configGate } }
        set { locked { _configGate = newValue } }
    }
    var stateGate: MockURLProtocol.ResponseGate? {
        get { locked { _stateGate } }
        set { locked { _stateGate = newValue } }
    }
    /// Holds the detail route's answer (the ability probe and Django's confirmation).
    var detailGate: MockURLProtocol.ResponseGate? {
        get { locked { _detailGate } }
        set { locked { _detailGate = newValue } }
    }
    var contentGate: MockURLProtocol.ResponseGate? {
        get { locked { _contentGate } }
        set { locked { _contentGate = newValue } }
    }
    var patchGate: MockURLProtocol.ResponseGate? {
        get { locked { _patchGate } }
        set { locked { _patchGate = newValue } }
    }
    var onContentCompletion: (@Sendable () -> Void)? {
        get { locked { _onContentCompletion } }
        set { locked { _onContentCompletion = newValue } }
    }
    var children: [[String: Any]] {
        get { locked { _children } }
        set { locked { _children = newValue } }
    }

    var isOffline: Bool {
        get { locked { _isOffline } }
        set { locked { _isOffline = newValue } }
    }
    /// The document's `abilities.update` the detail route answers.
    var canUpdate: Bool {
        get { locked { _canUpdate } }
        set { locked { _canUpdate = newValue } }
    }
    /// The detail route answers 503, like a failing server or a captive portal.
    var detailFails: Bool {
        get { locked { _detailFails } }
        set { locked { _detailFails = newValue } }
    }
    /// The detail route answers this status instead (403, 404: an answer about the document).
    var detailStatus: Int {
        get { locked { _detailStatus } }
        set { locked { _detailStatus = newValue } }
    }
    /// The detail route's headers for a non-200 answer (a JSON refusal confirms; HTML does not).
    var detailHeaders: [String: String] {
        get { locked { _detailHeaders } }
        set { locked { _detailHeaders = newValue } }
    }
    /// The collaboration route's status and headers (a 404/403 is a refusal only as JSON).
    var stateStatus: Int {
        get { locked { _stateStatus } }
        set { locked { _stateStatus = newValue } }
    }
    var stateHeaders: [String: String] {
        get { locked { _stateHeaders } }
        set { locked { _stateHeaders = newValue } }
    }
    /// The `formatted-content` route's status and headers.
    var formattedStatus: Int {
        get { locked { _formattedStatus } }
        set { locked { _formattedStatus = newValue } }
    }
    var formattedHeaders: [String: String] {
        get { locked { _formattedHeaders } }
        set { locked { _formattedHeaders = newValue } }
    }
    /// The id the detail route's answer names (nil: the one asked for).
    var detailID: UUID? {
        get { locked { _detailID } }
        set { locked { _detailID = newValue } }
    }
    /// A failure that is not the server's answer about the document (review R1).
    enum DetailFailure: String {
        /// An HTML 404: no view for the route (a proxy during a rollout).
        case routeNotFound
        /// A 200 whose body does not decode.
        case decoding
        /// A transport timeout.
        case timeout
    }
    var detailFailure: DetailFailure? {
        get { locked { _detailFailure } }
        set { locked { _detailFailure = newValue } }
    }
    var releaseVersion: String {
        get { locked { _releaseVersion } }
        set { locked { _releaseVersion = newValue } }
    }
    var collaborationWsUrl: String? {
        get { locked { _collaborationWsUrl } }
        set { locked { _collaborationWsUrl = newValue } }
    }
    /// The org whose room holds the state; any other org answers an empty page, as the
    /// collaboration server does for a room nobody writes. Nil serves every org.
    var stateOrg: String? {
        get { locked { _stateOrg } }
        set { locked { _stateOrg = newValue } }
    }
    /// An org whose room answers 404 with JSON, as the collaboration server does for a page it
    /// does not hold.
    var refusingOrg: String? {
        get { locked { _refusingOrg } }
        set { locked { _refusingOrg = newValue } }
    }
    var patchedUpdates: [Data] { locked { _patched } }
    var titles: [String] { locked { _titles } }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    func install() {
        MockURLProtocol.stubHandler = { [self] request in
            log.record(request)
            if isOffline {
                return .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
            }
            let url = request.url?.absoluteString ?? ""  // `URL.path` drops the trailing slash
            let json = ["Content-Type": "application/json"]
            if url.hasSuffix("/config/") {
                let socket = collaborationWsUrl.map { #"","COLLABORATION_WS_URL":"\#($0)"# } ?? ""
                return .init(
                    statusCode: 200, headers: json,
                    body: Data(#"{"RELEASE_VERSION":"\#(releaseVersion)\#(socket)"}"#.utf8),
                    error: nil, releasedBy: configGate)
            }
            if url.hasSuffix("/users/me/") {
                return .init(
                    statusCode: 200, headers: json, body: Data(#"{"id":"\#(owner.uuidString)"}"#.utf8), error: nil)
            }
            if url.contains("/collaboration/ydoc/") {
                if request.httpMethod == "PATCH" {
                    let body =
                        (try? JSONSerialization.jsonObject(with: bodyData(from: request) ?? Data()))
                        as? [String: String]
                    if let update = body?["update"].flatMap({ Data(base64Encoded: $0) }) {
                        locked { _patched.append(update) }
                    }
                    return .init(statusCode: 204, headers: [:], body: Data(), error: nil, releasedBy: patchGate)
                }
                if let refusingOrg, url.contains("/ydoc/v1/\(refusingOrg)/") {
                    return .init(statusCode: 404, headers: json, body: Data("{}".utf8), error: nil)
                }
                let inRoom = stateOrg.map { url.contains("/ydoc/v1/\($0)/") } ?? true
                let doc = inRoom ? mutableState.base64EncodedString() : ""
                let body = try! JSONSerialization.data(withJSONObject: ["doc": doc])
                return .init(
                    statusCode: stateStatus, headers: stateHeaders, body: body, error: nil, releasedBy: stateGate)
            }
            if url.contains("/collaboration/rollback/") {
                return .init(statusCode: 200, headers: json, body: Data("{}".utf8), error: nil)
            }
            if url.contains("formatted-content") {
                guard formattedStatus == 200 else {
                    return .init(
                        statusCode: formattedStatus, headers: formattedHeaders, body: Data(), error: nil,
                        releasedBy: contentGate)
                }
                let id = request.url!.path.split(separator: "/").first { UUID(uuidString: String($0)) != nil }!
                let object: [String: Any] = [
                    "id": String(id), "title": formattedTitle ?? serverTitle, "content": serverContent,
                    "created_at": "2026-11-07T10:00:00Z", "updated_at": formattedUpdatedAt ?? serverUpdatedAt,
                ]
                return .init(
                    statusCode: 200, headers: json, body: try! JSONSerialization.data(withJSONObject: object),
                    error: nil, releasedBy: contentGate, onCompletion: onContentCompletion)
            }
            if url.contains("/children/") {
                if request.httpMethod == "POST" {
                    let body =
                        (try? JSONSerialization.jsonObject(with: bodyData(from: request) ?? Data()))
                        as? [String: Any]
                    let child: [String: Any] = [
                        "id": UUID().uuidString.lowercased(),
                        "title": (body?["title"] as? String) ?? "",
                        "excerpt": NSNull(),
                        "abilities": ["update": true],
                        "computed_link_reach": "restricted",
                        "computed_link_role": NSNull(),
                        "created_at": serverUpdatedAt,
                        "creator": NSNull(),
                        "depth": 2,
                        "link_role": "reader",
                        "link_reach": "restricted",
                        "numchild": 0,
                        "path": "00010002",
                        "updated_at": serverUpdatedAt,
                        "user_role": "owner",
                    ]
                    locked { _children.append(child) }
                    return .init(
                        statusCode: 201, headers: json, body: try! JSONSerialization.data(withJSONObject: child),
                        error: nil)
                }
                let page: [String: Any] = ["count": children.count, "results": children]
                return .init(
                    statusCode: 200, headers: json, body: try! JSONSerialization.data(withJSONObject: page),
                    error: nil)
            }
            if request.httpMethod == "GET", url.hasSuffix("/"),
                let id = url.split(separator: "/").last.flatMap({ UUID(uuidString: String($0)) })
            {
                if detailFails { return .init(statusCode: 503, headers: [:], body: Data(), error: nil) }
                if detailStatus != 200 {
                    return .init(
                        statusCode: detailStatus, headers: detailHeaders, body: Data(), error: nil,
                        releasedBy: detailGate)
                }
                switch detailFailure {
                case .routeNotFound:
                    return .init(
                        statusCode: 404, headers: ["Content-Type": "text/html"],
                        body: Data("<html><body>Not Found</body></html>".utf8), error: nil)
                case .decoding:
                    return .init(
                        statusCode: 200, headers: json, body: Data(#"{"id": "not-a-uuid"}"#.utf8), error: nil)
                case .timeout:
                    return .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.timedOut))
                case nil:
                    break
                }
                let detail: [String: Any] = [
                    "id": (detailID ?? id).uuidString.lowercased(), "title": serverTitle, "excerpt": NSNull(),
                    "abilities": ["update": canUpdate], "computed_link_reach": "restricted",
                    "computed_link_role": NSNull(), "created_at": "2026-11-07T10:00:00Z", "creator": NSNull(),
                    "depth": 1, "link_role": "reader", "link_reach": "restricted", "numchild": 0, "path": "0001",
                    "updated_at": serverUpdatedAt, "user_role": "owner",
                ]
                return .init(
                    statusCode: 200, headers: json, body: try! JSONSerialization.data(withJSONObject: detail),
                    error: nil)
            }
            if request.httpMethod == "PATCH" {
                let body =
                    (try? JSONSerialization.jsonObject(with: bodyData(from: request) ?? Data())) as? [String: Any]
                if let title = body?["title"] as? String { locked { _titles.append(title) } }
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            }
            return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
        }
    }
}
