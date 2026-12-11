import XCTest

@testable import Schrift
@testable import SchriftCore

/// The split view's "reopen the last document" store and decision. The view wiring itself is
/// covered by the store and restorer tests; the compact shell never builds `HomeSplitView`.
@MainActor
final class LastOpenedDocumentTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private var suiteName: String!
    private let origin = "https://docs.example.org"
    private let accountA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let accountB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let documentID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!

    override func setUp() {
        super.setUp()
        suiteName = "LastOpenedDocumentTests.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: suiteName)!
        SignedInUserStore(userDefaults: userDefaults).remember(accountA)
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeStore() -> LastOpenedDocumentStore {
        LastOpenedDocumentStore(userDefaults: userDefaults)
    }

    // MARK: - Store

    func testStoreRoundTripsTheDocument() {
        makeStore().remember(documentID, serverOrigin: origin)

        XCTAssertEqual(makeStore().documentID(serverOrigin: origin), documentID)
    }

    func testStoreScopesByAccount() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let signedInUser = SignedInUserStore(userDefaults: userDefaults)

        signedInUser.remember(accountB)
        XCTAssertNil(store.documentID(serverOrigin: origin))
        signedInUser.remember(accountA)
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testStoreScopesByServer() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)

        XCTAssertNil(store.documentID(serverOrigin: "https://other.example.org"))
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testNoAccountReadsAndWritesNothing() {
        SignedInUserStore(userDefaults: userDefaults).clear()
        let store = makeStore()

        store.remember(documentID, serverOrigin: origin)

        XCTAssertNil(store.documentID(serverOrigin: origin))
        XCTAssertNil(userDefaults.data(forKey: "dev.llun.Schrift.lastOpenedDocuments"))
    }

    func testForgetDropsOnlyThatAccountAndServer() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let other = UUID()
        store.remember(other, serverOrigin: "https://other.example.org")

        store.forget(serverOrigin: origin)

        XCTAssertNil(store.documentID(serverOrigin: origin))
        XCTAssertEqual(store.documentID(serverOrigin: "https://other.example.org"), other)
    }

    func testRemoveAllClearsEverything() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)

        store.removeAll()

        XCTAssertNil(store.documentID(serverOrigin: origin))
    }

    func testAnUnreadableBlobReadsAsEmptyAndIsReplacedBySaving() {
        userDefaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.lastOpenedDocuments")
        let store = makeStore()
        XCTAssertNil(store.documentID(serverOrigin: origin))

        store.remember(documentID, serverOrigin: origin)

        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    // MARK: - Restore decision

    func testNothingRememberedDoesNothing() {
        XCTAssertEqual(
            lastOpenedDocumentRestore(
                remembered: nil, listIsKnown: true, contains: { _ in true }, isPendingDelete: { _ in false }),
            .none)
    }

    func testUnknownListWaitsRatherThanForgetting() {
        XCTAssertEqual(
            lastOpenedDocumentRestore(
                remembered: documentID, listIsKnown: false, contains: { _ in false },
                isPendingDelete: { _ in false }),
            .wait)
    }

    func testMissingDocumentIsForgotten() {
        XCTAssertEqual(
            lastOpenedDocumentRestore(
                remembered: documentID, listIsKnown: true, contains: { _ in false },
                isPendingDelete: { _ in false }),
            .forget)
    }

    func testPendingDeleteIsForgotten() {
        XCTAssertEqual(
            lastOpenedDocumentRestore(
                remembered: documentID, listIsKnown: true, contains: { _ in true },
                isPendingDelete: { _ in true }),
            .forget)
    }

    func testPresentDocumentOpens() {
        XCTAssertEqual(
            lastOpenedDocumentRestore(
                remembered: documentID, listIsKnown: true, contains: { _ in true },
                isPendingDelete: { _ in false }),
            .open(documentID))
    }

    // MARK: - Restorer

    func testDeepLinkSelectionWins() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)

        XCTAssertNil(
            restorer.restore(
                serverOrigin: origin, hasSelection: true, listIsKnown: true,
                contains: { _ in true }, isPendingDelete: { _ in false }))
        // The launch selection is final: a later attempt does not override it.
        XCTAssertNil(
            restorer.restore(
                serverOrigin: origin, hasSelection: false, listIsKnown: true,
                contains: { _ in true }, isPendingDelete: { _ in false }))
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
    }

    func testRestoresOnce() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)

        XCTAssertEqual(
            restorer.restore(
                serverOrigin: origin, hasSelection: false, listIsKnown: true,
                contains: { _ in true }, isPendingDelete: { _ in false }), documentID)
        XCTAssertNil(
            restorer.restore(
                serverOrigin: origin, hasSelection: false, listIsKnown: true,
                contains: { _ in true }, isPendingDelete: { _ in false }))
    }

    func testUnknownListRetriesWhenTheListArrives() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)

        XCTAssertNil(
            restorer.restore(
                serverOrigin: origin, hasSelection: false, listIsKnown: false,
                contains: { _ in false }, isPendingDelete: { _ in false }))
        XCTAssertEqual(store.documentID(serverOrigin: origin), documentID)
        XCTAssertEqual(
            restorer.restore(
                serverOrigin: origin, hasSelection: false, listIsKnown: true,
                contains: { _ in true }, isPendingDelete: { _ in false }), documentID)
    }

    func testMissingDocumentIsForgottenAndNotOpened() {
        let store = makeStore()
        store.remember(documentID, serverOrigin: origin)
        let restorer = LastOpenedDocumentRestorer(store: store)

        XCTAssertNil(
            restorer.restore(
                serverOrigin: origin, hasSelection: false, listIsKnown: true,
                contains: { _ in false }, isPendingDelete: { _ in false }))
        XCTAssertNil(store.documentID(serverOrigin: origin))
    }

    func testRememberAndForget() {
        let restorer = LastOpenedDocumentRestorer(store: makeStore())

        restorer.remember(documentID, serverOrigin: origin)
        XCTAssertEqual(makeStore().documentID(serverOrigin: origin), documentID)

        restorer.forget(serverOrigin: origin)
        XCTAssertNil(makeStore().documentID(serverOrigin: origin))
    }
}
