import XCTest

@testable import Schrift
@testable import SchriftCore

final class PendingWatchTickStoreTests: XCTestCase {
    private var directory: URL!
    private let origin = "https://docs.example"
    private let owner = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    private let documentID = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("PendingWatchTick-\(UUID())")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        super.tearDown()
    }

    private func store(origin: String? = nil) -> PendingWatchTickStore {
        let store = PendingWatchTickStore(directory: directory)
        store.setServerOrigin(origin ?? self.origin)
        return store
    }

    private func tick(owner: UUID? = nil, ordinal: Int = 0, text: String = "Buy milk") -> WatchTick {
        WatchTick(
            id: UUID(), documentID: documentID, ownerUserID: owner ?? self.owner, ordinal: ordinal,
            text: text, itemCount: 1, checked: true, madeAt: Date(timeIntervalSince1970: 1_000_000))
    }

    func testTicksSurviveANewStoreOverTheSameDirectory() {
        let store = store()
        let first = tick()
        let second = tick(ordinal: 1, text: "Ship")
        store.append(first)
        store.append(second)

        XCTAssertEqual(self.store().ticks, [first, second])
    }

    func testAppendingTheSameIDReplacesIt() {
        let store = store()
        let original = tick()
        store.append(original)
        let replacement = WatchTick(
            id: original.id, documentID: original.documentID, ownerUserID: original.ownerUserID,
            ordinal: original.ordinal, text: original.text, itemCount: original.itemCount, checked: false,
            madeAt: original.madeAt)
        store.append(replacement)

        XCTAssertEqual(store.ticks, [replacement])
    }

    func testRemoveDropsOnlyThatTick() {
        let store = store()
        let first = tick()
        let second = tick(ordinal: 1, text: "Ship")
        store.append(first)
        store.append(second)
        store.remove(first.id)

        XCTAssertEqual(store.ticks, [second])
    }

    func testRemoveAllEmptiesTheStore() {
        let store = store()
        store.append(tick())
        store.removeAll()

        XCTAssertEqual(store.ticks, [])
    }

    /// The store is one file, not per-account: the applier refuses another
    /// account's tick, so a tick left by a previous sign-in is still readable
    /// (and droppable) rather than silently lost.
    func testAnotherAccountsTickIsKeptForTheApplierToRefuse() {
        let store = store()
        let foreign = tick(owner: UUID())
        store.append(foreign)

        XCTAssertEqual(store.ticks, [foreign])
    }

    func testAnotherServersTickIsDropped() {
        let other = store(origin: "https://other.example")
        other.append(tick())

        XCTAssertEqual(store().ticks, [])
    }

    func testATickReceivedWhileSignedOutIsAdoptedByTheNextServer() {
        let signedOut = PendingWatchTickStore(directory: directory)
        let received = tick()
        signedOut.append(received)

        XCTAssertEqual(store().ticks, [received])
        // Adopted for this server: another server's session no longer sees it.
        XCTAssertEqual(store(origin: "https://other.example").ticks, [])
    }
}
