import XCTest

@testable import Schrift
@testable import SchriftCore

/// The download on real stores, over a server `MockURLProtocol` plays.
@MainActor
final class OfflineDownloaderTests: XCTestCase {
    private let origin = "https://docs.example.org"
    private let owner = pagedID(900)
    private var directory: URL!
    private var defaults: UserDefaults!
    private var log: RequestRecorder!
    private var server: Server!
    private var network: FakeNetworkPath!
    private var coordinator: DocumentSaveCoordinator!
    private var registry: NativeSessionRegistry!

    /// Pages 1 and 5 at the top; 2 and 3 under 1; 4 under 2.
    private final class Server: @unchecked Sendable {
        private let lock = NSLock()
        private var statuses: [Int: [Int]] = [:]
        private var updated: [Int: String] = [:]
        private var subtreeUpdated: [Int: String] = [:]
        private var states: [Int: Data] = [:]
        private var hidden: Set<Int> = []
        private var shortened: Int?
        private var held: (number: Int, gate: MockURLProtocol.ResponseGate)?
        static let paths = [
            1: "0000001", 2: "00000010000001", 3: "00000010000002", 4: "000000100000010000001", 5: "0000002",
        ]
        static let children = [0: [1, 5], 1: [2, 3], 2: [4]]

        /// The statuses page `number`'s body answers with, one per request, before 200s.
        func answer(_ number: Int, with codes: [Int]) { lock.withLock { statuses[number] = codes } }
        func edit(_ number: Int) { lock.withLock { updated[number] = "2026-02-15T10:30:00Z" } }
        /// Moves `subtree_updated_at` on `number` without changing its own `updated_at` (a child edited).
        func bumpSubtree(_ number: Int) { lock.withLock { subtreeUpdated[number] = "2026-03-01T10:30:00Z" } }
        /// The next answer about the subpages of `number` is a 404 that waits for `gate`.
        func hold(under number: Int, until gate: MockURLProtocol.ResponseGate) {
            lock.withLock { held = (number, gate) }
        }
        /// The list under `number` names a second page, which is gone when asked for.
        func cutShort(under number: Int) { lock.withLock { shortened = number } }
        /// The account lost page `number`: no list names it any more.
        func hide(_ number: Int) { lock.withLock { _ = hidden.insert(number) } }
        func setState(_ number: Int, _ state: Data) { lock.withLock { states[number] = state } }

        private func date(_ number: Int) -> String { updated[number] ?? "2026-01-15T10:30:00Z" }

        private func row(_ number: Int) -> String {
            let path = Self.paths[number]!
            let subtreeField = subtreeUpdated[number].map { #""subtree_updated_at": "\#($0)", "# } ?? ""
            return """
                {"id": "\(pagedID(number).uuidString.lowercased())", "title": "Doc \(number)", "excerpt": null,
                 "abilities": {}, "created_at": "2026-01-15T10:30:00Z", "creator": null,
                 "depth": \(path.count / 7), "link_role": "reader", "link_reach": "restricted",
                 "numchild": \(Self.children[number]?.count ?? 0), "path": "\(path)",
                 \(subtreeField)"updated_at": "\(date(number))", "user_role": "owner", "is_favorite": false}
                """
        }

        func respond(_ request: URLRequest) -> MockURLProtocol.Stub {
            lock.withLock {
                let path = request.url!.path
                let number = Self.paths.keys.first { path.contains(pagedID($0).uuidString.lowercased()) } ?? 0
                func json(_ body: String, _ status: Int = 200, _ headers: [String: String] = [:])
                    -> MockURLProtocol.Stub
                {
                    .init(
                        statusCode: status, headers: ["Content-Type": "application/json"].merging(headers) { $1 },
                        body: Data(body.utf8), error: nil)
                }
                if path.contains("formatted-content") {
                    if let code = statuses[number]?.first {
                        statuses[number]?.removeFirst()
                        return json("{}", code, code == 429 ? ["Retry-After": "7"] : [:])
                    }
                    return json(
                        """
                        {"id": "\(pagedID(number).uuidString.lowercased())", "title": "Doc \(number)",
                         "content": "Text \(number) of \(date(number))", "created_at": "2026-01-15T10:30:00Z",
                         "updated_at": "\(date(number))"}
                        """)
                }
                if let state = states[number], path.contains("ydoc") {
                    return json(#"{"doc": "\#(state.base64EncodedString())"}"#)
                }
                if let (parent, gate) = held, parent == number, path.contains("children") {
                    held = nil
                    return .init(
                        statusCode: 404, headers: ["Content-Type": "application/json"], body: Data("{}".utf8),
                        error: nil, releasedBy: gate)
                }
                let rows = (Self.children[number] ?? []).filter { !hidden.contains($0) }.map(row).joined(separator: ",")
                let isShortened = shortened == number
                if isShortened, (requestedPage(request) ?? 1) > 1 { return json("{}", 404) }
                let next = isShortened ? #""https://elsewhere.example/?page=2""# : "null"
                return json(#"{"count": 9, "next": \#(next), "previous": null, "results": [\#(rows)]}"#)
            }
        }
    }

    /// The network the download asks about before it uses it.
    private final class Costly: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isOn: Bool {
            get { lock.withLock { value } }
            set { lock.withLock { value = newValue } }
        }
    }
    private let costly = Costly()
    private var gate: SleepGate!
    private var holdsSleeps = false

    override func setUp() async throws {
        try await super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("OfflineDownloader-\(UUID())")
        defaults = InMemoryUserDefaults()
        SignedInUserStore(userDefaults: defaults).remember(owner)
        let log = RequestRecorder()
        let server = Server()
        self.log = log
        self.server = server
        gate = SleepGate()
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return server.respond(request)
        }
        network = FakeNetworkPath(userDefaults: defaults)
        let client = makeClient()
        coordinator = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: ReplicaStore(
                directory: directory.appendingPathComponent("replicas"),
                ownershipStore: ReplicaOwnershipStore(userDefaults: defaults)),
            contentCache: DocumentContentCacheStore(
                root: directory.appendingPathComponent("cache"), serverOrigin: client.serverOrigin,
                userDefaults: defaults),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            serverOrigin: client.serverOrigin, sleep: neverSleep)
        registry = NativeSessionRegistry()
        coordinator.nativeSessions = registry
    }

    override func tearDown() async throws {
        MockURLProtocol.reset()
        try? FileManager.default.removeItem(at: directory)
        try await super.tearDown()
    }

    private func makeClient() -> DocsAPIClient {
        DocsAPIClient(
            baseURL: URL(string: origin + "/api/v1.0/")!, session: MockURLProtocol.makeSession(), cookieProvider: { [] }
        )
    }

    private func makeDownloader() -> OfflineDownloader {
        let costly = costly
        let gate: SleepGate? = holdsSleeps ? self.gate : nil
        let downloader = OfflineDownloader(
            client: makeClient(), saveCoordinator: coordinator, availability: network.availability,
            signedInUser: SignedInUserStore(userDefaults: defaults), isCostlyNetwork: { costly.isOn },
            sleep: { duration in
                if let gate { try await gate.sleep(duration) }
            })
        downloader.update(isActive: true, signInGeneration: 0)
        return downloader
    }

    private var cache: DocumentContentCacheStore { coordinator.contentCache }

    private func isDone(_ downloader: OfflineDownloader) -> Bool {
        if case .downloaded = downloader.status { true } else { false }
    }

    private func isPaused(_ downloader: OfflineDownloader) -> Bool {
        if case .paused = downloader.status { true } else { false }
    }

    /// Lets every paced request go until `condition` holds.
    private func release(
        until condition: @escaping @MainActor () -> Bool, file: StaticString = #filePath, line: UInt = #line
    ) async {
        await waitUntil(file: file, line: line) {
            if condition() { return true }
            self.gate.releaseAll()
            return false
        }
    }

    private func bodyRequests(_ number: Int) -> Int {
        log.count(ofMethod: "GET", urlContaining: "\(pagedID(number).uuidString.lowercased())/formatted-content")
    }

    func testItDownloadsEveryPageAndSubpageAndSearchFindsTheirText() async throws {
        let downloader = makeDownloader()
        XCTAssertEqual(downloader.status, .never)
        await downloader.start()
        await waitUntil { self.isDone(downloader) }

        guard case .downloaded(5, 0, _) = downloader.status else { return XCTFail("\(downloader.status)") }
        for n in 1...5 { XCTAssertTrue(cache.hasContent(for: pagedID(n)), "page \(n)") }
        XCTAssertEqual(cache.offlineLibrary?.children(of: pagedID(1))?.map(\.id), [pagedID(2), pagedID(3)])

        // Offline, a subpage no list on this device names is found by its text.
        network.setSatisfied(false)
        await waitUntil { self.network.availability.isOffline }
        let search = SearchViewModel(
            client: makeClient(), store: RecentSearchesStore(userDefaults: defaults), saveCoordinator: coordinator,
            signedInUser: SignedInUserStore(userDefaults: defaults), availability: network.availability,
            listCache: DocumentCacheStore(userDefaults: defaults), childrenCache: coordinator.childrenCache,
            contentCache: cache)
        search.query = "Text 4"
        await search.search()
        XCTAssertEqual(search.resultSet.all.map(\.id), [pagedID(4)])
    }

    func testUpdateFetchesOnlyWhatChanged() async throws {
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        server.edit(3)
        // Docs 6.2.0 also moves the parent's `subtree_updated_at`; the downloader's freshness check
        // must keep using `updated_at` so page 1's unchanged body is not re-downloaded.
        server.bumpSubtree(1)
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertEqual((1...5).map(bodyRequests), [1, 1, 2, 1, 1])
        XCTAssertEqual(cache.content(for: pagedID(3))?.markdown, "Text 3 of 2026-02-15T10:30:00Z")
    }

    /// Top-level listing requests `ordering=created_at` so edits mid-listing cannot shift rows
    /// across pages; child listings stay ordered by `path` with no `ordering` parameter.
    func testTopLevelListingOrdersByCreatedAtAndChildrenSendNoOrdering() async throws {
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }

        let topLevel = log.urls.filter { $0.contains("/documents/?") }
        let children = log.urls.filter { $0.contains("/children/") }
        XCTAssertFalse(topLevel.isEmpty)
        XCTAssertFalse(children.isEmpty)
        XCTAssertTrue(topLevel.allSatisfy { $0.contains("ordering=created_at") })
        XCTAssertTrue(children.allSatisfy { !$0.contains("ordering=") })
    }

    func testPagesTheAccountLostLeaveTheDevice() async throws {
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        server.hide(2)  // and page 4 under it
        server.edit(5)
        server.answer(5, with: [403])
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertEqual((1...5).filter { cache.hasContent(for: pagedID($0)) }, [1, 3])
        XCTAssertEqual(cache.offlineLibrary?.pages.map(\.id), [pagedID(1), pagedID(3)])
    }

    /// Its unchanged subpage goes too: nothing would ask for it, since its date did not move.
    func testAPageLostAfterItWasListedTakesItsSubpages() async throws {
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        server.edit(2)
        server.answer(2, with: [403])
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertEqual((1...5).filter { cache.hasContent(for: pagedID($0)) }, [1, 3, 5])
        XCTAssertEqual(cache.offlineLibrary?.dropped, [])
    }

    /// The first download asks for every page, so the lost parent's subpage is still waiting.
    func testASubpageIsNotAskedForAfterItsParentIsLost() async throws {
        server.answer(2, with: [403])
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertEqual(bodyRequests(4), 0)
        guard case .downloaded(3, 0, _) = downloader.status else { return XCTFail("\(downloader.status)") }
    }

    /// The list got shorter between two of its pages: that says nothing about the parent.
    func testAMissingLaterPageOfAListKeepsItsParent() async throws {
        server.cutShort(under: 1)
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        guard case .downloaded(5, 0, _) = downloader.status else { return XCTFail("\(downloader.status)") }
    }

    func testAMovedPageStaysWhenItsOldParentIsDeleted() async throws {
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        coordinator.completeDocumentMove(documentID: pagedID(2), row: nil, newParentID: pagedID(5))
        cache.remove(documentID: pagedID(1))
        XCTAssertEqual(cache.offlineLibrary?.pages.map(\.id), [pagedID(5), pagedID(2), pagedID(4)])
        XCTAssertEqual(cache.offlineLibrary?.children(of: pagedID(5))?.map(\.id), [pagedID(2)])
        XCTAssertEqual(cache.offlineLibrary?.children(of: pagedID(2))?.map(\.id), [pagedID(4)])
    }

    func testALostPageThatIsOpenLeavesOnceItIsClosed() async throws {
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        server.hide(5)
        coordinator.retainOpenEditor(documentID: pagedID(5))
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertTrue(cache.hasContent(for: pagedID(5)))
        XCTAssertEqual(cache.offlineLibrary?.pages.count, 4)

        coordinator.releaseOpenEditor(documentID: pagedID(5))
        downloader.update(isActive: false, signInGeneration: 0)
        XCTAssertFalse(cache.hasContent(for: pagedID(5)))
    }

    /// The listing under way already has the page and its subpage, so it starts over.
    func testAPageDeletedInTheAppDuringTheFirstListingIsNotListed() async throws {
        holdsSleeps = true
        let downloader = makeDownloader()
        await downloader.start()
        await release(until: {
            self.log.count(ofMethod: "GET", urlContaining: "/children") == 1 && self.gate.pendingCount == 1
        })
        server.hide(2)
        coordinator.completeImmediateDelete(documentID: pagedID(2))
        await release(until: { self.isDone(downloader) })
        XCTAssertEqual(cache.offlineLibrary?.pages.map(\.id), [pagedID(1), pagedID(5), pagedID(3)])
        XCTAssertEqual(bodyRequests(4), 0)
    }

    func testAMoveDuringTheListingStartsItOver() async throws {
        holdsSleeps = true
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.gate.pendingCount == 1 }
        coordinator.completeDocumentMove(documentID: pagedID(5), row: nil, newParentID: nil)
        await release(until: { self.isDone(downloader) })
        XCTAssertEqual(
            log.count(ofMethod: "GET", urlContaining: "\(pagedID(1).uuidString.lowercased())/children"), 2)
    }

    /// A page made after the download is no page of the library, but what moved below it is.
    func testDeletingANewParentTakesThePagesMovedUnderIt() async throws {
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        coordinator.completeDocumentMove(documentID: pagedID(2), row: nil, newParentID: pagedID(77))
        coordinator.completeImmediateDelete(documentID: pagedID(77))
        XCTAssertEqual((1...5).filter { cache.hasContent(for: pagedID($0)) }, [1, 3, 5])
    }

    func testMobileDataIsAskedAboutFirst() async throws {
        costly.isOn = true
        let downloader = makeDownloader()
        await downloader.start()
        XCTAssertTrue(downloader.asksAboutCostlyNetwork)
        XCTAssertEqual(downloader.status, .never)
        XCTAssertTrue(log.urls.isEmpty)
        downloader.startOnCostlyNetwork()
        await waitUntil { self.isDone(downloader) }
    }

    func testLeavingWiFiMidwayPausesInsteadOfUsingMobileData() async throws {
        holdsSleeps = true
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.gate.pendingCount == 1 }
        let sent = log.urls.count
        costly.isOn = true
        gate.releaseAll()
        await waitUntil { self.isPaused(downloader) }
        XCTAssertEqual(log.urls.count, sent)
        await downloader.start()
        XCTAssertTrue(downloader.asksAboutCostlyNetwork)
        XCTAssertFalse(gate.durations.contains(.seconds(60)), "it waits for the user, not for a minute")
    }

    func testItWaitsAsLongAsTheServersRateLimitSays() async throws {
        server.answer(1, with: [429])
        holdsSleeps = true
        let downloader = makeDownloader()
        await downloader.start()
        await release(until: { self.gate.durations.last == .seconds(7) })
        XCTAssertEqual(bodyRequests(1), 1)
        await release(until: { self.isDone(downloader) })
        XCTAssertTrue(cache.hasContent(for: pagedID(1)))
        // Shorter than a second by the time since the last request; none at all on a very slow machine.
        let paces = gate.durations.filter { $0 != .seconds(7) }
        XCTAssertTrue(paces.allSatisfy { $0 <= .seconds(1) })
        XCTAssertFalse(paces.isEmpty, "requests are paced")
    }

    func testItGoesOnWhereItStoppedAfterThePauseAndAfterARelaunch() async throws {
        holdsSleeps = true
        var downloader = makeDownloader()
        await downloader.start()
        XCTAssertEqual(downloader.status, .finding)
        await release(until: { self.cache.hasContent(for: pagedID(1)) && self.gate.pendingCount == 1 })
        XCTAssertEqual(downloader.status, .downloading(done: 1, total: 5))
        downloader.update(isActive: false, signInGeneration: 0)
        XCTAssertEqual(downloader.status, .paused(done: 1, total: 5))

        holdsSleeps = false
        downloader = makeDownloader()
        await waitUntil { self.isDone(downloader) }
        XCTAssertEqual(bodyRequests(1), 1, "a page already here is not fetched again")
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/children/"), 2, "nor listed again")
    }

    func testStopStaysStoppedUntilContinue() async throws {
        holdsSleeps = true
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.gate.pendingCount == 1 }
        downloader.stop()
        downloader.update(isActive: false, signInGeneration: 0)
        downloader.update(isActive: true, signInGeneration: 0)
        XCTAssertTrue(isPaused(downloader))
        await downloader.start()
        XCTAssertFalse(isPaused(downloader))
        downloader.stop()
    }

    func testAPageTheServerCannotSendIsCountedAndADeletedOneIsDropped() async throws {
        server.answer(3, with: [500])
        server.answer(5, with: [404])
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        guard case .downloaded(4, 1, _) = downloader.status else { return XCTFail("\(downloader.status)") }
        XCTAssertNil(cache.content(for: pagedID(3)))
    }

    func testStopEndsTheWaitAfterFailures() async throws {
        for n in 1...5 { server.answer(n, with: [503]) }
        holdsSleeps = true
        let downloader = makeDownloader()
        await downloader.start()
        await release(until: { self.isPaused(downloader) && self.gate.pendingCount == 1 })
        downloader.stop()
        await waitUntil { self.gate.pendingCount == 0 }
        XCTAssertTrue(isPaused(downloader))
    }

    func testAServerThatKeepsFailingPausesTheDownloadForAMinute() async throws {
        for n in 1...5 { server.answer(n, with: [503]) }
        holdsSleeps = true
        let downloader = makeDownloader()
        await downloader.start()
        await release(until: { self.isPaused(downloader) && self.gate.pendingCount == 1 })
        XCTAssertEqual((1...5).map(bodyRequests).reduce(0, +), 3)
        XCTAssertEqual(gate.durations.last, .seconds(60))
        await release(until: { self.isDone(downloader) })
    }

    func testAnotherAccountSeesNothingOfTheDownload() async throws {
        holdsSleeps = true
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.gate.pendingCount == 1 }
        let user = SignedInUserStore(userDefaults: defaults)
        user.clear()
        user.remember(pagedID(901))
        downloader.update(isActive: true, signInGeneration: 1)
        XCTAssertEqual(downloader.status, .never)
        XCTAssertNil(cache.offlineLibrary)
    }

    /// The answer to a request of a run that was stopped must not end the run that replaced it.
    func testALateRefusalOfAStoppedRunChangesNothing() async throws {
        let first = makeDownloader()
        await first.start()
        await waitUntil { self.isDone(first) }

        let held = MockURLProtocol.ResponseGate()
        server.hold(under: 2, until: held)
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        downloader.stop()
        await downloader.start()
        held.open()
        await waitUntil { self.isDone(downloader) }
        XCTAssertEqual(cache.offlineLibrary?.pages.count, 5)
        XCTAssertEqual((1...5).filter { cache.hasContent(for: pagedID($0)) }, [1, 2, 3, 4, 5])
    }

    func testAPageWaitingToBeDeletedIsLeftAlone() async throws {
        coordinator.recordPendingDelete(documentID: pagedID(1), ownerUserID: owner)
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertEqual(bodyRequests(1), 0)
        XCTAssertFalse(cache.hasContent(for: pagedID(1)))
    }

    /// Its subpages' text would stay otherwise: nothing names them any more.
    func testADeletedPagesSubpagesLeaveTheDeviceToo() async throws {
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        coordinator.completeImmediateDelete(documentID: pagedID(2))
        guard case .downloaded(3, 0, _) = downloader.status else { return XCTFail("\(downloader.status)") }
        XCTAssertFalse(cache.hasContent(for: pagedID(4)))
    }

    func testARefusedConnectionAfterTheMobileDataQuestionStartsNothing() async throws {
        let first = makeDownloader()
        await first.start()
        await waitUntil { self.isDone(first) }
        costly.isOn = true
        await first.start()
        network.setSatisfied(false)
        await waitUntil { self.network.availability.isOffline }
        first.startOnCostlyNetwork()
        XCTAssertTrue(isDone(first), "the finished download stays finished")
    }

    func testTheRowSaysWhatTheDownloadIsDoing() {
        let loc = LocalizationStore(userDefaults: defaults)
        loc.language = .english
        let now = Date()
        let rows: [(OfflineDownloader.Status, title: String, action: String?, subtitle: String)] = [
            (.never, "Download all pages", nil, "Open and search them without a connection"),
            (.finding, "Downloading pages", "Stop", "Finding pages"),
            (.downloading(done: 128, total: 342), "Downloading pages", "Stop", "128 of 342"),
            (.paused(done: 128, total: 342), "Download paused", "Continue", "128 of 342"),
            (.downloaded(pages: 342, missing: 0, at: now), "Downloaded for offline", "Update", "342 pages · Today"),
            (.downloaded(pages: 342, missing: 3, at: now), "Downloaded for offline", "Update", "339 of 342 · Today"),
        ]
        for row in rows {
            XCTAssertEqual(loc[row.0.titleKey], row.title)
            XCTAssertEqual(row.0.actionKey.map { loc[$0] }, row.action)
            let subtitle = offlineDownloadSubtitle(row.0, loc: loc) ?? ""
            XCTAssertTrue(subtitle.hasPrefix(row.subtitle), subtitle)
        }
    }

    func testUnsentWorkIsLeftAsItIs() async throws {
        coordinator.contentCache.save(
            CachedDocumentContent(documentID: pagedID(1), title: "Mine", markdown: "Before", syncedAt: Date()))
        PendingDraftStore(userDefaults: defaults, serverOrigin: origin).save(
            PendingDraft(documentID: pagedID(1), title: "Mine", markdown: "Typed offline", updatedAt: Date()))
        XCTAssertNotNil(coordinator.storedDraft(documentID: pagedID(1)))
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertEqual(bodyRequests(1), 0)
        XCTAssertEqual(cache.content(for: pagedID(1))?.markdown, "Before")
    }

    // MARK: - Pages opened before (they have a replica)

    private func state(_ texts: [String], after earlier: Data? = nil) throws -> Data {
        let markdown = texts.joined(separator: "\n\n")
        let blocks = MarkdownYjs.blockNoteBlocks(from: markdown, serverOrigin: origin)
        guard let earlier else { return BlockNoteYjs.encode(blocks, clientID: 1) }
        let doc = YDoc(clientID: 2)
        defer { doc.destroy() }
        try doc.applyUpdate(YUpdateDecoder.decode(earlier), origin: .remote)
        let update = try XCTUnwrap(
            BlockNoteIncrementalSave.update(
                serverState: earlier, newBlocks: blocks, baseBlocks: nil, serverOrigin: origin))
        try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
        return try YStateEncoder.encodeStateAsUpdate(doc, since: [:])
    }

    private func replicaText(_ scope: ReplicaScope) throws -> String {
        let restored = try XCTUnwrap(coordinator.replicaStore.restore(for: scope))
        let doc = YDoc(clientID: 99)
        defer { doc.destroy() }
        for update in [restored.checkpoint] + restored.updates {
            try doc.applyUpdate(YUpdateDecoder.decode(update), origin: .remote)
        }
        return String(describing: NativeBlockProjection.project(doc).blocks.map(BlockSnapshot.init))
    }

    private func makeReplica(_ state: Data) throws -> ReplicaScope {
        coordinator.noteServerConfig(ServerConfig(releaseVersion: "6.1.1"))
        let scope = ReplicaScope(serverOrigin: origin, ownerUserID: owner, org: "docs", documentID: pagedID(5))
        _ = try coordinator.replicaStore.create(for: scope, checkpoint: state)
        return scope
    }

    func testAPageOpenedBeforeShowsTheUpdateOffline() async throws {
        let old = try state(["First words"])
        let scope = try makeReplica(old)
        server.setState(5, try state(["First words", "Added on the web"], after: old))
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertTrue(try replicaText(scope).contains("Added on the web"))
        XCTAssertTrue(cache.hasContent(for: pagedID(5)))
        XCTAssertTrue(coordinator.mayRemoveCleanNativeReplica(scope: scope), "nothing is waiting to be sent")
    }

    func testTheCachedCopyNeverGetsAheadOfTheReplica() async throws {
        // The server has no state to give: the replica stays, so the cached copy must too.
        let scope = try makeReplica(try state(["First words"]))
        server.setState(5, Data())
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertFalse(cache.hasContent(for: pagedID(5)))
        XCTAssertTrue(try replicaText(scope).contains("First words"))
    }

    func testALostPagesReplicaLeavesToo() async throws {
        let scope = try makeReplica(try state(["First words"]))
        server.answer(5, with: [403])
        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }
        XCTAssertNil(try coordinator.replicaStore.restore(for: scope))
    }

    func testRefreshingAReplicaCompactsOnceCoveredEntriesReachThreshold() async throws {
        let base = try state(["First words"])
        let scope = try makeReplica(base)
        let peer = YDoc(clientID: 77)
        defer { peer.destroy() }
        try peer.applyUpdate(YUpdateDecoder.decode(base), origin: .remote)
        let blocks = NativeBlockProjection.project(peer).blocks
        let blockID = try XCTUnwrap(blocks.first?.id)
        let writer = BlockNoteWriter(doc: peer)
        let threshold = ReplicaSaveAdapter.compactionJournalThreshold
        for index in 0..<(threshold - 1) {
            let update = try writer.replaceText(block: blockID, range: index..<index, with: "a")
            _ = try coordinator.replicaStore.append(
                update, for: scope, commandID: UUID(), baseRevision: UInt64(index), origin: .remote)
        }
        _ = try writer.replaceText(block: blockID, range: 0..<0, with: "Refreshed ")
        server.setState(5, try YStateEncoder.encodeStateAsUpdate(peer, since: [:]))

        let downloader = makeDownloader()
        await downloader.start()
        await waitUntil { self.isDone(downloader) }

        let manifest = try XCTUnwrap(coordinator.replicaStore.manifest(for: scope))
        XCTAssertTrue(manifest.journal.isEmpty, "refreshReplica should compact once covered segments hit the threshold")
        XCTAssertTrue(try replicaText(scope).contains("Refreshed "))
    }
}
