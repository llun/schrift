import XCTest

@testable import Schrift
@testable import SchriftCore

final class PendingWatchTickStoreTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private let suiteName = "dev.llun.Schrift.tests.PendingWatchTickStoreTests.\(UUID().uuidString)"
    private let owner = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    private let documentID = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!

    override func setUp() {
        super.setUp()
        userDefaults = UserDefaults(suiteName: suiteName)
        userDefaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func tick(owner: UUID? = nil, ordinal: Int = 0, text: String = "Buy milk") -> WatchTick {
        WatchTick(
            id: UUID(), documentID: documentID, ownerUserID: owner ?? self.owner, ordinal: ordinal,
            text: text, checked: true, madeAt: Date(timeIntervalSince1970: 1_000_000))
    }

    func testTicksSurviveANewStoreOverTheSameDefaults() {
        let store = PendingWatchTickStore(userDefaults: userDefaults)
        let first = tick()
        let second = tick(ordinal: 1, text: "Ship")
        store.append(first)
        store.append(second)

        XCTAssertEqual(PendingWatchTickStore(userDefaults: userDefaults).ticks, [first, second])
    }

    func testAppendingTheSameIDReplacesIt() {
        let store = PendingWatchTickStore(userDefaults: userDefaults)
        let original = tick()
        store.append(original)
        let replacement = WatchTick(
            id: original.id, documentID: original.documentID, ownerUserID: original.ownerUserID,
            ordinal: original.ordinal, text: original.text, checked: false, madeAt: original.madeAt)
        store.append(replacement)

        XCTAssertEqual(store.ticks, [replacement])
    }

    func testRemoveDropsOnlyThatTick() {
        let store = PendingWatchTickStore(userDefaults: userDefaults)
        let first = tick()
        let second = tick(ordinal: 1, text: "Ship")
        store.append(first)
        store.append(second)
        store.remove(first.id)

        XCTAssertEqual(store.ticks, [second])
    }

    func testRemoveAllEmptiesTheStore() {
        let store = PendingWatchTickStore(userDefaults: userDefaults)
        store.append(tick())
        store.removeAll()

        XCTAssertEqual(store.ticks, [])
    }

    /// The store is one blob, not per-account: the applier refuses another
    /// account's tick, so a tick left by a previous sign-in is still readable
    /// (and droppable) rather than silently lost.
    func testAnotherAccountsTickIsKeptForTheApplierToRefuse() {
        let store = PendingWatchTickStore(userDefaults: userDefaults)
        let foreign = tick(owner: UUID())
        store.append(foreign)

        XCTAssertEqual(store.ticks, [foreign])
    }
}
