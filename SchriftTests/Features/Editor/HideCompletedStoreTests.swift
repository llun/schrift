import XCTest

@testable import Schrift
@testable import SchriftCore

/// The per-document "Hide completed" preference: the pure helpers and the capped,
/// account-and-server-scoped store. `NativeNavigationTests` opens the editor over it.
final class HideCompletedStoreTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private var suiteName: String!
    private let origin = "https://docs.example.org"
    private let accountA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    override func setUp() {
        super.setUp()
        suiteName = "HideCompletedStoreTests.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: suiteName)!
        SignedInUserStore(userDefaults: userDefaults).remember(accountA)
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    // MARK: - Pure helpers

    func testRecordingKeepsTheMostRecentlyTurnedOn() {
        var entries: [String: Date] = [:]
        for index in 0..<5 {
            entries = recordingHideCompleted(
                savedAt: Date(timeIntervalSince1970: Double(index)), forKey: "k\(index)", in: entries, limit: 3)
        }
        XCTAssertEqual(Set(entries.keys), ["k2", "k3", "k4"])
    }

    func testRecordingNeverEvictsTheEntryBeingRecorded() {
        let entries = recordingHideCompleted(
            savedAt: Date(timeIntervalSince1970: 1), forKey: "new",
            in: ["a": Date(timeIntervalSince1970: 100)], limit: 1)
        XCTAssertEqual(Set(entries.keys), ["new"])
    }

    func testMovingCarriesThePreferenceOntoTheServerID() {
        let savedAt = Date(timeIntervalSince1970: 5)
        let entries = movingHideCompleted(from: "old", to: "new", in: ["old": savedAt])
        XCTAssertNil(entries["old"])
        XCTAssertEqual(entries["new"], savedAt)
    }

    func testMovingWithoutAnEntryChangesNothing() {
        let entries = movingHideCompleted(from: "old", to: "new", in: ["other": Date(timeIntervalSince1970: 1)])
        XCTAssertEqual(Set(entries.keys), ["other"])
    }

    func testMovingNeverOverwritesAnEntryAlreadyUnderTheServerID() {
        let newer = Date(timeIntervalSince1970: 10)
        let entries = movingHideCompleted(
            from: "old", to: "new", in: ["old": Date(timeIntervalSince1970: 5), "new": newer])
        XCTAssertNil(entries["old"])
        XCTAssertEqual(entries["new"], newer)
    }

    // MARK: - Store

    func testOffIsTheDefaultAndStoresNothing() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        let id = UUID()
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: id))
        store.setHidden(false, serverOrigin: origin, documentID: id)
        XCTAssertNil(userDefaults.data(forKey: "dev.llun.Schrift.hideCompleted"))
    }

    /// What a reopened document reads: a fresh store over the same suite answers on.
    func testReopeningReadsTheRememberedPreference() {
        let id = UUID()
        HideCompletedStore(userDefaults: userDefaults).setHidden(true, serverOrigin: origin, documentID: id)
        XCTAssertTrue(HideCompletedStore(userDefaults: userDefaults).isHidden(serverOrigin: origin, documentID: id))
    }

    func testShowCompletedForgetsIt() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        let id = UUID()
        store.setHidden(true, serverOrigin: origin, documentID: id)
        store.setHidden(false, serverOrigin: origin, documentID: id)
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: id))
    }

    func testScopesByAccount() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        let id = UUID()
        store.setHidden(true, serverOrigin: origin, documentID: id)
        let signedInUser = SignedInUserStore(userDefaults: userDefaults)

        signedInUser.remember(UUID(uuidString: "22222222-2222-4222-8222-222222222222")!)
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: id))
        signedInUser.clear()
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: id))
        // No known account: nothing is saved.
        let unsaved = UUID()
        store.setHidden(true, serverOrigin: origin, documentID: unsaved)
        signedInUser.remember(accountA)
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: unsaved))
        XCTAssertTrue(store.isHidden(serverOrigin: origin, documentID: id))
    }

    func testScopesByServer() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        let id = UUID()
        store.setHidden(true, serverOrigin: origin, documentID: id)
        XCTAssertFalse(store.isHidden(serverOrigin: "https://other.example.org", documentID: id))
        XCTAssertTrue(store.isHidden(serverOrigin: origin, documentID: id))
    }

    func testScopesByDocument() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        let id = UUID()
        store.setHidden(true, serverOrigin: origin, documentID: id)
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: UUID()))
    }

    func testCapsEntriesLeastRecentlyTurnedOnFirst() {
        var clock = 0.0
        let store = HideCompletedStore(
            userDefaults: userDefaults, limit: 2,
            now: {
                clock += 1
                return Date(timeIntervalSince1970: clock)
            })
        let ids = (0..<3).map { _ in UUID() }
        for id in ids {
            store.setHidden(true, serverOrigin: origin, documentID: id)
        }
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: ids[0]))
        XCTAssertTrue(store.isHidden(serverOrigin: origin, documentID: ids[1]))
        XCTAssertTrue(store.isHidden(serverOrigin: origin, documentID: ids[2]))
    }

    func testRemoveDropsOnlyThatDocument() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        let first = UUID()
        let second = UUID()
        store.setHidden(true, serverOrigin: origin, documentID: first)
        store.setHidden(true, serverOrigin: origin, documentID: second)

        store.remove(serverOrigin: origin, documentID: first)

        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: first))
        XCTAssertTrue(store.isHidden(serverOrigin: origin, documentID: second))
    }

    func testRemovingAnAbsentPreferenceWritesNothing() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        store.remove(serverOrigin: origin, documentID: UUID())
        XCTAssertNil(userDefaults.data(forKey: "dev.llun.Schrift.hideCompleted"))
    }

    /// The id migration: an offline-created page whose create synced keeps its preference
    /// under the server id and forgets the dead local one.
    func testMoveCarriesThePreferenceOntoTheServerID() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        let localID = UUID()
        let serverID = UUID()
        store.setHidden(true, serverOrigin: origin, documentID: localID)

        store.move(from: localID, to: serverID, serverOrigin: origin)

        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: localID))
        XCTAssertTrue(store.isHidden(serverOrigin: origin, documentID: serverID))
    }

    func testRemoveAllClearsEverything() {
        let store = HideCompletedStore(userDefaults: userDefaults)
        let id = UUID()
        store.setHidden(true, serverOrigin: origin, documentID: id)
        store.removeAll()
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: id))
    }

    func testAnUnreadableBlobReadsAsOffAndIsReplacedBySaving() {
        userDefaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.hideCompleted")
        let store = HideCompletedStore(userDefaults: userDefaults)
        let id = UUID()
        XCTAssertFalse(store.isHidden(serverOrigin: origin, documentID: id))

        store.setHidden(true, serverOrigin: origin, documentID: id)
        XCTAssertTrue(store.isHidden(serverOrigin: origin, documentID: id))
    }
}
