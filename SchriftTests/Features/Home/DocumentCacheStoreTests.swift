import XCTest

@testable import Schrift

final class DocumentCacheStoreTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private var suiteName: String!

    override func setUp() {
        super.setUp()
        suiteName = "DocumentCacheStoreTests.\(UUID().uuidString)"
        userDefaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        userDefaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    private func makeStore() -> DocumentCacheStore {
        DocumentCacheStore(userDefaults: userDefaults)
    }

    private func makeDocument(id: String, title: String) -> Document {
        Document(
            id: UUID(uuidString: id)!,
            title: title,
            excerpt: nil,
            abilities: DocumentAbilities(),
            linkReach: .restricted,
            linkRole: .reader,
            computedLinkReach: nil,
            computedLinkRole: nil,
            isFavorite: false,
            depth: 1,
            numchild: 0,
            path: "0001",
            createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0),
            userRole: .owner,
            creator: nil
        )
    }

    func testLoadPinnedDocumentsReturnsEmptyArrayWhenNoCacheExists() {
        let store = makeStore()

        XCTAssertTrue(store.loadPinnedDocuments().isEmpty)
    }

    func testLoadRecentDocumentsReturnsNilWhenNeverCached() {
        let store = makeStore()

        XCTAssertNil(store.loadRecentDocuments())
    }

    func testSaveAndLoadPinnedDocumentsRoundTrips() {
        let store = makeStore()
        let document = makeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Pinned Doc")

        store.savePinnedDocuments([document])

        XCTAssertEqual(store.loadPinnedDocuments(), [document])
    }

    func testSaveAndLoadRecentDocumentsRoundTrips() {
        let store = makeStore()
        let document = makeDocument(id: "22222222-2222-4222-8222-222222222222", title: "Recent Doc")

        store.saveRecentDocuments([document])

        XCTAssertEqual(store.loadRecentDocuments(), [document])
    }

    func testCachedEmptyListIsDistinctFromNeverCached() {
        // A never-cached list reads nil; a cached empty list (a real fetch
        // result) reads []. The UI's one first-run spinner keys off that split.
        XCTAssertNil(makeStore().loadRecentDocuments())

        let store = makeStore()
        store.saveRecentDocuments([])
        XCTAssertEqual(store.loadRecentDocuments(), [])
    }

    func testPinnedAndRecentCachesAreIndependent() {
        let store = makeStore()
        let pinned = makeDocument(id: "55555555-5555-4555-8555-555555555555", title: "Pinned")
        let recent = makeDocument(id: "66666666-6666-4666-8666-666666666666", title: "Recent")

        store.savePinnedDocuments([pinned])
        store.saveRecentDocuments([recent])

        XCTAssertEqual(store.loadPinnedDocuments(), [pinned])
        XCTAssertEqual(store.loadRecentDocuments(), [recent])
    }

    /// A list written before lists recorded their server (the same stable key, no server stamp)
    /// may be another server's: it reads as never cached, vouches for no account, is left alone by
    /// edits, and the next fetch replaces it.
    func testAListWithNoServerRecordedIsNotShownAndAFetchReplacesIt() {
        let legacy = makeDocument(id: "77777777-7777-4777-8777-777777777777", title: "Legacy Doc")
        let account = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        for key in ["Recent", "Pinned", "SharedWithMe"] {
            userDefaults.set(try! encoder.encode([legacy]), forKey: "dev.llun.Schrift.cached\(key)Documents")
            userDefaults.set(account.uuidString, forKey: "dev.llun.Schrift.cached\(key)Documents.fetchedFor")
        }
        userDefaults.set(9, forKey: "dev.llun.Schrift.cachedSharedWithMeDocuments.totalCount")
        let store = makeStore()

        XCTAssertNil(store.loadRecentDocuments())
        XCTAssertEqual(store.loadPinnedDocuments(), [])
        XCTAssertNil(store.loadSharedWithMeDocuments())
        XCTAssertNil(store.loadSharedWithMeTotalCount())
        XCTAssertNil(store.recentDocumentsOwner())
        XCTAssertEqual(store.documents(fetchedFor: account), [])
        XCTAssertNil(store.document(for: legacy.id))

        let fetched = makeDocument(id: "88888888-8888-4888-8888-888888888888", title: "Fetched")
        store.saveRecentDocuments([fetched], fetchedFor: account)

        XCTAssertEqual(store.loadRecentDocuments(), [fetched])
        XCTAssertEqual(store.recentDocumentsOwner(), account)
    }

    /// One server's lists are never another's, even for the same account id (one id can exist on
    /// two servers): not read, not vouched for, not edited; the other server's fetch replaces them.
    func testAnotherServersListsAreNotShownOrEdited() {
        let account = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let doc = makeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Server A")
        let serverA = DocumentCacheStore(userDefaults: userDefaults, serverOrigin: "https://a.example.org")
        let serverB = DocumentCacheStore(userDefaults: userDefaults, serverOrigin: "https://b.example.org")
        serverA.savePinnedDocuments([doc], fetchedFor: account)
        serverA.saveRecentDocuments([doc], fetchedFor: account)
        serverA.saveSharedWithMeDocuments([doc], totalCount: 3, fetchedFor: account)

        XCTAssertEqual(serverB.loadPinnedDocuments(), [])
        XCTAssertNil(serverB.loadRecentDocuments())
        XCTAssertNil(serverB.loadSharedWithMeDocuments())
        XCTAssertNil(serverB.loadSharedWithMeTotalCount())
        XCTAssertNil(serverB.recentDocumentsOwner())
        XCTAssertNil(serverB.sharedWithMeDocumentsOwner())
        XCTAssertEqual(serverB.documents(fetchedFor: account), [])
        XCTAssertNil(serverB.document(for: doc.id))

        serverB.removeDocument(doc.id)
        serverB.removeRecentDocument(doc.id)
        serverB.setFavorite(doc.id, isFavorite: false, document: nil)
        serverB.insertRecentDocument(makeDocument(id: "22222222-2222-4222-8222-222222222222", title: "Server B"))

        XCTAssertEqual(serverA.loadPinnedDocuments(), [doc], "server B's edits leave server A's lists alone")
        XCTAssertEqual(serverA.loadRecentDocuments(), [doc])
        XCTAssertEqual(serverA.loadSharedWithMeDocuments(), [doc])
        XCTAssertEqual(serverA.loadSharedWithMeTotalCount(), 3)
        XCTAssertEqual(serverA.documents(fetchedFor: account), [doc, doc, doc])

        serverB.saveRecentDocuments([], fetchedFor: account)

        XCTAssertEqual(serverB.loadRecentDocuments(), [])
        XCTAssertNil(serverA.loadRecentDocuments(), "dropped, to re-download on server A")
    }

    /// With no server known there is no list to read or write.
    func testAStoreWithNoServerReadsAndWritesNothing() {
        let unbound = DocumentCacheStore(userDefaults: userDefaults, serverOrigin: "")
        let doc = makeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Doc")
        unbound.savePinnedDocuments([doc])
        unbound.saveRecentDocuments([doc])
        unbound.saveSharedWithMeDocuments([doc], totalCount: 1)

        XCTAssertNil(unbound.loadRecentDocuments())
        XCTAssertNil(unbound.loadSharedWithMeDocuments())
        XCTAssertNil(unbound.loadSharedWithMeTotalCount())
        XCTAssertNil(userDefaults.data(forKey: "dev.llun.Schrift.cachedRecentDocuments"))
        XCTAssertNil(userDefaults.data(forKey: "dev.llun.Schrift.cachedPinnedDocuments"))
        XCTAssertNil(userDefaults.object(forKey: "dev.llun.Schrift.cachedSharedWithMeDocuments.totalCount"))
    }

    func testLoadSharedWithMeDocumentsReturnsNilWhenNeverCached() {
        let store = makeStore()

        XCTAssertNil(store.loadSharedWithMeDocuments())
    }

    func testSharedWithMeCacheRoundTrips() {
        let store = makeStore()
        let withMe = makeDocument(id: "88888888-8888-4888-8888-888888888888", title: "With Me")

        store.saveSharedWithMeDocuments([withMe])

        XCTAssertEqual(store.loadSharedWithMeDocuments(), [withMe])
    }

    /// What a landed deletion owes the lists that were showing the document. Without it the
    /// row survives until the next *successful* fetch — which is exactly what a deletion
    /// queued offline does not have.
    func testRemoveDocumentStripsItFromEveryCachedList() {
        let store = makeStore()
        let doomed = makeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Doomed")
        let kept = makeDocument(id: "22222222-2222-4222-8222-222222222222", title: "Kept")
        store.savePinnedDocuments([doomed, kept])
        store.saveRecentDocuments([kept, doomed])
        store.saveSharedWithMeDocuments([doomed])

        store.removeDocument(doomed.id)

        XCTAssertEqual(store.loadPinnedDocuments(), [kept])
        XCTAssertEqual(store.loadRecentDocuments(), [kept])
        XCTAssertEqual(store.loadSharedWithMeDocuments(), [], "cached and empty, which is a real answer")
    }

    /// **Never fabricates.** nil (never fetched) and `[]` (fetched, empty) are read as
    /// different everywhere — nil is what lets a screen show its one first-run placeholder —
    /// so a list that never existed must not be written into being by a deletion.
    func testRemoveDocumentNeverFabricatesAnUncachedList() {
        let store = makeStore()

        store.removeDocument(UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)

        XCTAssertNil(store.loadRecentDocuments())
        XCTAssertNil(store.loadSharedWithMeDocuments())
        XCTAssertNil(userDefaults.data(forKey: "dev.llun.Schrift.cachedPinnedDocuments"))
    }

    func testInitClearsStrandedSharedByMeCache() {
        // A previous app version cached a shared-by-me list; a new store must
        // drop that now-unread key on init.
        userDefaults.set(Data("stale".utf8), forKey: "dev.llun.Schrift.cachedSharedByMeDocuments")

        _ = makeStore()

        XCTAssertNil(userDefaults.data(forKey: "dev.llun.Schrift.cachedSharedByMeDocuments"))
    }

    // MARK: - Whose fetch wrote a list

    private let accountA = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    private let accountB = UUID(uuidString: "BBBBBBBB-BBBB-4BBB-8BBB-BBBBBBBBBBBB")!

    /// The lists survive sign-out, so only a list a fetch for this account wrote answers for it.
    func testDocumentsFetchedForAnAccountSkipListsWrittenForAnyoneElse() {
        let store = makeStore()
        let recent = makeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Recent")
        let pinned = makeDocument(id: "22222222-2222-4222-8222-222222222222", title: "Pinned")
        let shared = makeDocument(id: "33333333-3333-4333-8333-333333333333", title: "Shared")
        store.saveRecentDocuments([recent], fetchedFor: accountA)
        store.savePinnedDocuments([pinned], fetchedFor: accountB)
        store.saveSharedWithMeDocuments([shared])

        XCTAssertEqual(store.documents(fetchedFor: accountA).map(\.id), [recent.id])
        XCTAssertEqual(store.documents(fetchedFor: accountB).map(\.id), [pinned.id])
        XCTAssertEqual(store.loadSharedWithMeDocuments(), [shared], "an unstamped list still loads for Home")
    }

    func testASaveWithoutAnAccountClearsTheStamp() {
        let store = makeStore()
        let document = makeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Doc")
        store.saveRecentDocuments([document], fetchedFor: accountA)

        store.saveRecentDocuments([document])

        XCTAssertEqual(store.documents(fetchedFor: accountA), [])
    }

    /// Removing a row cannot add another account's documents, so the stamp stays; inserting
    /// one might, so it goes until the next fetch.
    func testRemovalsKeepTheStampAndInsertionsClearIt() {
        let store = makeStore()
        let kept = makeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Kept")
        let doomed = makeDocument(id: "22222222-2222-4222-8222-222222222222", title: "Doomed")
        let added = makeDocument(id: "33333333-3333-4333-8333-333333333333", title: "Added")
        store.saveRecentDocuments([kept, doomed], fetchedFor: accountA)
        store.savePinnedDocuments([kept, doomed], fetchedFor: accountA)

        store.removeDocument(doomed.id)
        store.setFavorite(kept.id, isFavorite: false, document: nil)
        XCTAssertEqual(store.documents(fetchedFor: accountA).map(\.id), [kept.id])

        store.insertRecentDocument(added)
        store.setFavorite(added.id, isFavorite: true, document: added)
        XCTAssertEqual(store.documents(fetchedFor: accountA), [])
    }

    /// Shared pages, so its header counts the server's total; offline that total comes from here,
    /// and it travels with the list: rewritten with it, cleared by a save without one, and one
    /// lower when a deletion strips a row the list held.
    func testTheSharedTotalIsSavedWithTheListAndFollowsItsRows() {
        let store = makeStore()
        let doomed = makeDocument(id: "11111111-1111-4111-8111-111111111111", title: "Doomed")
        let kept = makeDocument(id: "22222222-2222-4222-8222-222222222222", title: "Kept")
        XCTAssertNil(store.loadSharedWithMeTotalCount())

        store.saveSharedWithMeDocuments([doomed, kept], totalCount: 57)
        XCTAssertEqual(store.loadSharedWithMeTotalCount(), 57)

        store.removeDocument(UUID(uuidString: "33333333-3333-4333-8333-333333333333")!)
        XCTAssertEqual(store.loadSharedWithMeTotalCount(), 57, "a row the list never held")
        store.removeDocument(doomed.id)
        XCTAssertEqual(store.loadSharedWithMeTotalCount(), 56)

        store.saveSharedWithMeDocuments([kept])
        XCTAssertNil(store.loadSharedWithMeTotalCount(), "a list saved without a total keeps none")
    }

    /// Whose fetch wrote each paged list: a list loaded past page 1 keeps those rows across an
    /// automatic re-check only for the same account.
    func testListOwnersAreReadBack() {
        let store = makeStore()
        let account = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        XCTAssertNil(store.recentDocumentsOwner())

        store.saveRecentDocuments([], fetchedFor: account)
        store.saveSharedWithMeDocuments([], fetchedFor: account)

        XCTAssertEqual(store.recentDocumentsOwner(), account)
        XCTAssertEqual(store.sharedWithMeDocumentsOwner(), account)
    }
}
