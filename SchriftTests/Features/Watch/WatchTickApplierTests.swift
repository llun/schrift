import XCTest

@testable import Schrift
@testable import SchriftCore

/// The watch's ticks end to end on real stores: a coordinator over
/// `MockURLProtocol` (nothing reaches a network), a real registry and
/// `ReplicaStore`. Each tick is applied through a headless lease of the
/// document's replica, exactly as a media upload is.
@MainActor
final class WatchTickApplierTests: NativeEditingTestCase {
    private nonisolated static let origin = "https://docs.example"
    private nonisolated static let documentID = UUID(uuidString: "0b5d1c0e-7e4b-4c3b-9a35-5b8f3c9b8e11")!
    private nonisolated static let owner = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
    private nonisolated static let milkID = "c0000000-0000-4000-8000-000000000001"
    private nonisolated static let shipID = "c0000000-0000-4000-8000-000000000002"

    @MainActor
    private struct Device {
        let directory: URL
        let defaults: UserDefaults
        let scope: ReplicaScope
        var store: ReplicaStore {
            ReplicaStore(
                directory: directory.appendingPathComponent("replicas"),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults))
        }
    }

    @MainActor
    private struct App {
        let coordinator: DocumentSaveCoordinator
        let registry: NativeSessionRegistry
        let device: Device
        let log: RequestRecorder
    }

    private func check(_ id: String, _ text: String, checked: Bool = false) -> BlockNoteBlock {
        BlockNoteBlock(
            node: "checkListItem", props: Self.paragraphProps + [("checked", .bool(checked))],
            runs: [InlineRun(text)], id: id)
    }

    private func makeDevice(blocks: [BlockNoteBlock]? = nil, createReplica: Bool = true) throws -> Device {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("WatchTick-\(UUID())")
        let suite = "WatchTick.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        SignedInUserStore(userDefaults: defaults).remember(Self.owner)
        let scope = ReplicaScope(
            serverOrigin: Self.origin, ownerUserID: Self.owner, org: "docs", documentID: Self.documentID)
        let device = Device(directory: directory, defaults: defaults, scope: scope)
        if createReplica {
            let seed =
                blocks ?? [paragraph("p", "Intro"), check(Self.milkID, "Buy milk"), check(Self.shipID, "Ship it")]
            _ = try device.store.create(
                for: scope, checkpoint: BlockNoteYjs.encode(seed, clientID: 1))
        }
        addTeardownBlock {
            MockURLProtocol.reset()
            try? FileManager.default.removeItem(at: directory)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        return device
    }

    private func launch(_ device: Device, canUpdate: Bool = true, documentStatus: Int = 200, cachesPage: Bool = true)
        -> App
    {
        let client = DocsAPIClient(
            baseURL: URL(string: Self.origin + "/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let contentCache = DocumentContentCacheStore(directory: device.directory.appendingPathComponent("cache"))
        if cachesPage {
            contentCache.save(
                CachedDocumentContent(documentID: Self.documentID, title: "Doc", markdown: "", syncedAt: Date()))
        }
        let coordinator = DocumentSaveCoordinator(
            client: client,
            draftStore: PendingDraftStore(userDefaults: device.defaults, serverOrigin: client.serverOrigin),
            replicaStore: device.store,
            contentCache: contentCache,
            createStore: PendingDocumentCreateStore(userDefaults: device.defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: device.defaults, directory: device.directory.appendingPathComponent("bytes")),
            listCache: DocumentCacheStore(userDefaults: device.defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: device.defaults), serverOrigin: Self.origin,
            mediaCheckMaxAttempts: 1, mediaCheckRetryInterval: .milliseconds(1), backgroundTasks: .noop,
            isOnline: { true }, sleep: neverSleep)
        let registry = NativeSessionRegistry()
        coordinator.nativeSessions = registry
        coordinator.nativeCommitAttempts = 5
        coordinator.nativeCommitInterval = .milliseconds(10)
        addTeardownBlock { await registry.closeAll().value }
        let log = RequestRecorder()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let url = request.url?.absoluteString ?? ""
            switch request.httpMethod {
            case "GET" where url.hasSuffix("/config/"):
                return .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
            case "GET" where url.contains("/users/me/"):
                return .init(
                    statusCode: 200, headers: [:],
                    body: Data(
                        """
                        {"id": "55555555-5555-4555-8555-555555555555", "email": "a@b.c", \
                        "full_name": "Ana", "short_name": "Ana", "language": "en"}
                        """.utf8), error: nil)
            case "GET" where url.hasSuffix("documents/\(Self.documentID.uuidString.lowercased())/"):
                return .init(
                    statusCode: documentStatus, headers: [:],
                    body: documentStatus == 200 ? Self.documentJSON(update: canUpdate) : Data(), error: nil)
            case "PATCH" where url.contains("/collaboration/ydoc/"):
                return .init(statusCode: 204, headers: [:], body: Data(), error: nil)
            default:
                return .init(statusCode: 404, headers: [:], body: Data(), error: nil)
            }
        }
        return App(coordinator: coordinator, registry: registry, device: device, log: log)
    }

    private nonisolated static func documentJSON(update: Bool) -> Data {
        Data(
            """
            {"id": "\(documentID.uuidString.lowercased())", "title": "Doc", "excerpt": null,
             "abilities": {"update": \(update)}, "computed_link_reach": "restricted", "computed_link_role": null,
             "created_at": "2026-01-15T10:30:00Z", "creator": null, "depth": 1, "link_role": "reader",
             "link_reach": "restricted", "numchild": 0, "path": "0001", "updated_at": "2026-01-15T10:30:00Z",
             "user_role": "owner", "is_favorite": false}
            """.utf8)
    }

    // MARK: Formulas for the watch

    func testTheWatchTextHoldsTheReplicasFormulasAndFollowsTheReplica() throws {
        func encoded(_ blocks: [BlockNoteBlock]) -> Data { BlockNoteYjs.encode(blocks, clientID: 1) }
        let words = [paragraph("a", "Before"), paragraph("b", "After")]
        let formula = BlockNoteBlock(node: "mathBlock", props: [], runs: [InlineRun("x^2")], id: "m")
        let device = try makeDevice(blocks: [words[0], formula, words[1]])
        let app = launch(device)
        let cached = CachedDocumentContent(
            documentID: Self.documentID, title: "Doc", markdown: "Before\n\nAfter\n", syncedAt: Date())
        XCTAssertEqual(
            parseEditorBlocks(app.coordinator.watchMarkdown(for: cached)).map(\.text), ["Before", "x^2", "After"])

        try device.store.remove(for: device.scope)
        _ = try device.store.create(for: device.scope, checkpoint: encoded(words))
        XCTAssertEqual(app.coordinator.watchMarkdown(for: cached), cached.markdown)
    }

    func testAnotherAccountsReplicaGivesTheWatchNoFormula() throws {
        let formula = BlockNoteBlock(node: "mathBlock", props: [], runs: [InlineRun("x^2")], id: "m")
        let device = try makeDevice(blocks: [paragraph("a", "Before"), formula])
        let app = launch(device)
        SignedInUserStore(userDefaults: device.defaults).remember(UUID())
        let cached = CachedDocumentContent(
            documentID: Self.documentID, title: "Doc", markdown: "Before\n", syncedAt: Date())
        XCTAssertEqual(app.coordinator.watchMarkdown(for: cached), cached.markdown)
    }

    private func tick(
        ordinal: Int, text: String, itemCount: Int = 2, checked: Bool = true, owner: UUID? = nil,
        madeAt: Date = Date()
    ) -> WatchTick {
        WatchTick(
            id: UUID(), documentID: Self.documentID, ownerUserID: owner ?? Self.owner, ordinal: ordinal,
            text: text, itemCount: itemCount, checked: checked, madeAt: madeAt)
    }

    /// The replica as the journal replays it (what a relaunch restores).
    private func blocks(_ device: Device) throws -> [BlockSnapshot] {
        let restored = try XCTUnwrap(device.store.restore(for: device.scope))
        let replica = YDoc(clientID: 99)
        defer { replica.destroy() }
        try replica.applyUpdate(YUpdateDecoder.decode(restored.checkpoint), origin: .remote)
        for update in restored.updates { try replica.applyUpdate(YUpdateDecoder.decode(update), origin: .remote) }
        return NativeBlockProjection.project(replica).blocks.map(BlockSnapshot.init)
    }

    private func checked(_ blocks: [BlockSnapshot], _ id: String) -> Bool {
        blocks.first { $0.id == id }?.props.contains(ProjectedProp(key: "checked", value: .bool(true))) ?? false
    }

    private func localCommits(_ device: Device) throws -> Int {
        try XCTUnwrap(device.store.restore(for: device.scope)).manifest.journal.filter { $0.origin == .local }.count
    }

    private func patches(_ app: App) -> Int {
        app.log.count(ofMethod: "PATCH", urlContaining: "/collaboration/ydoc/")
    }

    // MARK: - Applying

    func testATickWritesOnlyTheMatchedItemsCheckedProp() async throws {
        let app = launch(try makeDevice())

        let result = await app.coordinator.applyWatchTick(tick(ordinal: 1, text: "Ship it"))

        XCTAssertEqual(result, .applied)
        let blocks = try blocks(app.device)
        XCTAssertFalse(checked(blocks, Self.milkID), "the other item is untouched")
        XCTAssertTrue(checked(blocks, Self.shipID))
        XCTAssertEqual(try localCommits(app.device), 1)
        await waitUntil { self.patches(app) == 1 }
        await waitUntil {
            if case .saved = app.coordinator.state(for: Self.documentID) { return true }
            return false
        }
        XCTAssertEqual(
            app.log.count(ofMethod: "PATCH", urlContaining: "/api/v1.0/documents/"), 0,
            "a watch checklist tick must not send a title PATCH")
    }

    func testATickOnAPageWithNoKnownTitleStillReachesTheServer() async throws {
        let app = launch(try makeDevice(), cachesPage: false)

        let outcome = await app.coordinator.applyWatchTick(tick(ordinal: 0, text: "Buy milk", checked: true))

        XCTAssertEqual(outcome, .applied)
        await waitUntil {
            if case .saved = app.coordinator.state(for: Self.documentID) { return true }
            return false
        }
        XCTAssertEqual(self.patches(app), 1)
        XCTAssertEqual(
            app.log.count(ofMethod: "PATCH", urlContaining: "/documents/\(Self.documentID.uuidString.lowercased())/"), 0
        )
    }

    func testAShiftedOrdinalStillAppliesByItsText() async throws {
        let app = launch(try makeDevice())

        let result = await app.coordinator.applyWatchTick(tick(ordinal: 0, text: "Ship it"))

        XCTAssertEqual(result, .applied)
        let blocks = try blocks(app.device)
        XCTAssertFalse(checked(blocks, Self.milkID))
        XCTAssertTrue(checked(blocks, Self.shipID))
    }

    func testAGoneItemWritesNothing() async throws {
        let app = launch(try makeDevice())

        let result = await app.coordinator.applyWatchTick(tick(ordinal: 0, text: "Deleted item"))

        XCTAssertEqual(result, .dropped)
        XCTAssertEqual(try localCommits(app.device), 0)
        XCTAssertEqual(patches(app), 0)
    }

    func testAnAlreadyMatchingItemWritesNothing() async throws {
        let app = launch(
            try makeDevice(blocks: [
                paragraph("p", "Intro"), check(Self.milkID, "Buy milk"),
                check(Self.shipID, "Ship it", checked: true),
            ]))

        let result = await app.coordinator.applyWatchTick(tick(ordinal: 1, text: "Ship it", checked: true))

        XCTAssertEqual(result, .dropped)
        XCTAssertEqual(try localCommits(app.device), 0)
        XCTAssertEqual(patches(app), 0)
    }

    func testAReaderDocumentWritesNothing() async throws {
        let app = launch(try makeDevice(), canUpdate: false)

        let result = await app.coordinator.applyWatchTick(tick(ordinal: 1, text: "Ship it"))

        XCTAssertEqual(result, .dropped)
        XCTAssertEqual(try localCommits(app.device), 0)
        XCTAssertEqual(patches(app), 0)
    }

    func testAnotherAccountsTickIsDropped() async throws {
        let app = launch(try makeDevice())

        let result = await app.coordinator.applyWatchTick(
            tick(ordinal: 1, text: "Ship it", owner: UUID()))

        XCTAssertEqual(result, .dropped)
        XCTAssertEqual(try localCommits(app.device), 0)
    }

    func testADocumentWithNoReplicaIsDroppedWithoutFetchingOrCreatingOne() async throws {
        let device = try makeDevice(createReplica: false)
        let app = launch(device)

        let result = await app.coordinator.applyWatchTick(tick(ordinal: 0, text: "Buy milk"))

        XCTAssertEqual(result, .dropped)
        XCTAssertTrue(app.log.methods.isEmpty, "nothing is fetched or created for a document with no replica")
        XCTAssertNil(try device.store.manifest(for: device.scope))
    }

    func testATransientRefusalKeepsTheTickForLater() async throws {
        let app = launch(try makeDevice(), documentStatus: 500)

        let result = await app.coordinator.applyWatchTick(tick(ordinal: 1, text: "Ship it"))

        XCTAssertEqual(result, .retry)
        XCTAssertEqual(try localCommits(app.device), 0)
        XCTAssertEqual(patches(app), 0)
    }

    // MARK: - Draining

    private func pendingStore(
        _ device: Device, origin: String = WatchTickApplierTests.origin
    ) -> PendingWatchTickStore {
        let store = PendingWatchTickStore(directory: device.directory.appendingPathComponent("pending"))
        store.setServerOrigin(origin)
        return store
    }

    func testDrainingAppliesTheStoredTickAndForgetsIt() async throws {
        let app = launch(try makeDevice())
        let store = pendingStore(app.device)
        store.append(tick(ordinal: 1, text: "Ship it"))
        let applier = WatchTickApplier(coordinator: app.coordinator, store: store)
        applier.saveSettleTimeout = .seconds(2)

        await applier.drain()

        XCTAssertEqual(store.ticks, [])
        XCTAssertEqual(applier.appliedCount, 1)
        XCTAssertTrue(checked(try blocks(app.device), Self.shipID))
        XCTAssertEqual(patches(app), 1, "the tick's save is handed over")
    }

    func testDrainingDropsATickOlderThanADay() async throws {
        let app = launch(try makeDevice())
        let store = pendingStore(app.device)
        store.append(tick(ordinal: 1, text: "Ship it", madeAt: Date().addingTimeInterval(-25 * 60 * 60)))
        let applier = WatchTickApplier(coordinator: app.coordinator, store: store)

        await applier.drain()

        XCTAssertEqual(store.ticks, [])
        XCTAssertEqual(applier.appliedCount, 0)
        XCTAssertEqual(try localCommits(app.device), 0)
        XCTAssertEqual(patches(app), 0)
    }

    func testDrainingDropsAnotherServersTick() async throws {
        let app = launch(try makeDevice())
        let store = pendingStore(app.device, origin: "https://other.example")
        store.append(tick(ordinal: 1, text: "Ship it"))
        store.setServerOrigin(Self.origin)
        let applier = WatchTickApplier(coordinator: app.coordinator, store: store)

        await applier.drain()

        XCTAssertEqual(store.ticks, [])
        XCTAssertEqual(applier.appliedCount, 0)
        XCTAssertEqual(try localCommits(app.device), 0)
        XCTAssertEqual(patches(app), 0)
    }
}
