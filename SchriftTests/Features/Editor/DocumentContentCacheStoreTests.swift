import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class DocumentContentCacheStoreTests: XCTestCase {
    // MARK: - contentCacheEvictions (pure, filesystem-free)

    private func entry(_ n: Int, minutesAgo: Int) -> ContentCacheIndexEntry {
        ContentCacheIndexEntry(
            id: UUID(uuidString: String(format: "%08d-0000-0000-0000-000000000000", n))!,
            syncedAt: Date(timeIntervalSince1970: 1_000_000 - TimeInterval(minutesAgo * 60))
        )
    }

    func testEvictionsAtOrUnderLimitReturnsEmpty() {
        XCTAssertEqual(contentCacheEvictions(index: [], limit: 2), [])
        XCTAssertEqual(contentCacheEvictions(index: [entry(1, minutesAgo: 0)], limit: 2), [])
        XCTAssertEqual(
            contentCacheEvictions(index: [entry(1, minutesAgo: 0), entry(2, minutesAgo: 5)], limit: 2),
            []
        )
    }

    func testEvictionsReturnsOldestBeyondLimit() {
        let index = [
            entry(1, minutesAgo: 10), entry(2, minutesAgo: 0), entry(3, minutesAgo: 20), entry(4, minutesAgo: 5),
        ]
        // Keep the 2 newest (2, 4); evict 1 and 3.
        XCTAssertEqual(
            Set(contentCacheEvictions(index: index, limit: 2)),
            Set([entry(1, minutesAgo: 0).id, entry(3, minutesAgo: 0).id]))
    }

    func testEvictionsKeepsNewestNBySyncedAt() {
        let index = [entry(1, minutesAgo: 3), entry(2, minutesAgo: 2), entry(3, minutesAgo: 1)]
        XCTAssertEqual(
            contentCacheEvictions(index: index, limit: 1), [entry(2, minutesAgo: 0).id, entry(1, minutesAgo: 0).id])
    }

    // MARK: - DocumentContentCacheStore

    private var directory: URL!
    private let documentID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!

    override func setUp() {
        super.setUp()
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("DocumentContentCacheStoreTests.\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: directory)
        directory = nil
        for name in suiteNames {
            UserDefaults(suiteName: name)?.removePersistentDomain(forName: name)
        }
        suiteNames = []
        super.tearDown()
    }

    /// Every suite `makeDefaults` built, removed in tearDown so no plist outlives its test.
    private var suiteNames: [String] = []

    private func makeStore(limit: Int = 50) -> DocumentContentCacheStore {
        DocumentContentCacheStore(directory: directory, limit: limit)
    }

    private func makeEntry(id: UUID? = nil, markdown: String = "# Hello") -> CachedDocumentContent {
        CachedDocumentContent(
            documentID: id ?? documentID,
            title: "Doc",
            markdown: markdown,
            syncedAt: Date(timeIntervalSince1970: 1_000_000)
        )
    }

    // MARK: - Offline library

    private func page(_ n: Int, path: String, updated: Int = 0) -> Document {
        let date = Date(timeIntervalSince1970: 1_000_000 + TimeInterval(updated))
        return Document(
            id: pagedID(n), title: "Doc \(n)", abilities: DocumentAbilities(), linkReach: .restricted,
            linkRole: .reader, isFavorite: false, depth: path.count / 7, numchild: 0, path: path, createdAt: date,
            updatedAt: date, userRole: nil, creator: nil)
    }

    private func library(_ pages: [Document]) -> OfflineLibrary {
        var library = OfflineLibrary(state: .finished)
        library.pages = pages
        return library
    }

    func testDownloadedPagesAreNeverEvictedAndDoNotCountTowardsTheLimit() {
        let store = makeStore(limit: 1)
        store.saveOfflineLibrary(library([page(1, path: "0000001"), page(2, path: "0000002")]))
        for n in 1...4 { store.save(makeEntry(id: pagedID(n))) }
        XCTAssertTrue(store.hasContent(for: pagedID(1)))
        XCTAssertTrue(store.hasContent(for: pagedID(2)))
        XCTAssertEqual([3, 4].filter { store.hasContent(for: pagedID($0)) }.count, 1)
        XCTAssertEqual(store.allContents().count, 3, "the library itself is no page")
    }

    func testTheLibraryNamesEachPagesChildrenInTreeOrder() {
        let pages = [
            page(1, path: "0000001"), page(3, path: "00000010000002"), page(2, path: "00000010000001"),
            page(4, path: "000000100000010000001"), page(5, path: "0000002"),
        ]
        let library = library(pages)
        XCTAssertEqual(library.children(of: pagedID(1))?.map(\.id), [pagedID(2), pagedID(3)])
        XCTAssertEqual(library.children(of: pagedID(5)), [])
        XCTAssertNil(library.children(of: pagedID(9)))
    }

    func testRemovingAPageDropsItAndItsSubpagesFromTheLibrary() {
        let store = makeStore()
        store.saveOfflineLibrary(
            library([page(1, path: "0000001"), page(2, path: "00000010000001"), page(3, path: "0000002")]))
        store.remove(documentID: pagedID(1))
        XCTAssertEqual(store.offlineLibrary?.pages.map(\.id), [pagedID(3)])
    }

    func testTheLibraryBelongsToItsAccountAndGoesAtSignOut() throws {
        let suite = "DocumentContentCacheStoreTests.\(UUID().uuidString)"
        suiteNames.append(suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let user = SignedInUserStore(userDefaults: defaults)
        let store = DocumentContentCacheStore(
            root: directory, serverOrigin: "https://docs.example.org", userDefaults: defaults)
        user.remember(pagedID(100))
        let session = user.session
        store.saveOfflineLibrary(library([page(1, path: "0000001")]), during: session)
        XCTAssertEqual(store.offlineLibrary?.pages.count, 1)

        user.clear()
        user.remember(pagedID(200))
        XCTAssertNil(store.offlineLibrary)
        store.saveOfflineLibrary(library([page(1, path: "0000001")]), during: session)
        XCTAssertNil(store.offlineLibrary, "a download of the previous account writes nothing here")

        user.remember(pagedID(100))
        store.removeAll()
        XCTAssertNil(store.offlineLibrary)
    }

    // MARK: - CRUD

    func testSaveThenContentRoundTrips() {
        let store = makeStore()
        let entry = makeEntry()
        store.save(entry)
        XCTAssertEqual(store.content(for: documentID), entry)
    }

    func testAllContentsListsEverySavedEntry() {
        let store = makeStore()
        let other = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        store.save(makeEntry())
        store.save(makeEntry(id: other, markdown: "Other"))
        XCTAssertEqual(Set(store.allContents().map(\.documentID)), [documentID, other])
    }

    func testAllContentsSkipsAnUndecodableFile() throws {
        let store = makeStore()
        store.save(makeEntry())
        try Data("not json".utf8).write(
            to: directory.appendingPathComponent("22222222-2222-4222-8222-222222222222.json"))
        XCTAssertEqual(store.allContents().map(\.documentID), [documentID])
    }

    func testAllContentsIsEmptyWithNoCacheDirectory() {
        XCTAssertEqual(makeStore().allContents(), [])
    }

    func testContentForUnknownDocumentReturnsNil() {
        XCTAssertNil(makeStore().content(for: documentID))
    }

    func testEntryWithServerUpdatedAtRoundTrips() {
        let store = makeStore()
        let entry = CachedDocumentContent(
            documentID: documentID,
            title: "Doc",
            markdown: "# Hello",
            syncedAt: Date(timeIntervalSince1970: 1_000_000),
            serverUpdatedAt: Date(timeIntervalSince1970: 999_999))
        store.save(entry)
        let loaded = store.content(for: documentID)
        XCTAssertEqual(loaded, entry)
        XCTAssertEqual(loaded?.serverUpdatedAt, Date(timeIntervalSince1970: 999_999))
    }

    /// An entry written before `serverUpdatedAt` existed must still decode — with
    /// that field nil (a truthful "unknown", not a fabricated timestamp).
    func testLegacyEntryWithoutServerUpdatedAtDecodesNil() {
        let store = makeStore()
        let file = directory.appendingPathComponent("\(documentID.uuidString.lowercased()).json")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // syncedAt is millisecondsSince1970 (matching the store's encoder).
        let legacyJSON = """
            {"documentID": "\(documentID.uuidString)", "title": "Doc", "markdown": "# Legacy", "syncedAt": 1000000000}
            """
        try? Data(legacyJSON.utf8).write(to: file)

        let loaded = store.content(for: documentID)
        XCTAssertEqual(loaded?.markdown, "# Legacy")
        XCTAssertNil(loaded?.serverUpdatedAt)
    }

    func testCorruptFileReturnsNil() {
        let store = makeStore()
        store.save(makeEntry())
        let file = directory.appendingPathComponent("\(documentID.uuidString.lowercased()).json")
        try? Data("not json".utf8).write(to: file)
        XCTAssertNil(store.content(for: documentID))
    }

    func testRemoveDeletesEntry() {
        let store = makeStore()
        store.save(makeEntry())
        store.remove(documentID: documentID)
        XCTAssertNil(store.content(for: documentID))
    }

    func testRemoveAllDeletesEveryEntry() {
        let store = makeStore()
        let other = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        store.save(makeEntry())
        store.save(makeEntry(id: other))
        store.removeAll()
        XCTAssertNil(store.content(for: documentID))
        XCTAssertNil(store.content(for: other))
    }

    func testIndependentInstancesShareTheDirectory() {
        // The store is stateless: a second instance over the same directory
        // sees the first instance's writes (spec §1 "Stateless").
        makeStore().save(makeEntry())
        XCTAssertEqual(makeStore().content(for: documentID), makeEntry())
    }

    // MARK: - Eviction

    func testSaveEvictsOldestBeyondLimit() throws {
        let store = makeStore(limit: 2)
        let a = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
        let b = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!
        let c = UUID(uuidString: "cccccccc-cccc-4ccc-8ccc-cccccccccccc")!
        store.save(makeEntry(id: a))
        store.save(makeEntry(id: b))
        // Force distinct, deterministic mtimes (mtime IS the eviction index).
        let fm = FileManager.default
        try fm.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 100)],
            ofItemAtPath: directory.appendingPathComponent("\(a.uuidString.lowercased()).json").path)
        try fm.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 200)],
            ofItemAtPath: directory.appendingPathComponent("\(b.uuidString.lowercased()).json").path)
        store.save(makeEntry(id: c))  // triggers eviction; c has mtime "now"
        XCTAssertNil(store.content(for: a), "oldest entry is evicted")
        XCTAssertNotNil(store.content(for: b))
        XCTAssertNotNil(store.content(for: c))
    }

    // MARK: - Backup exclusion

    func testCacheDirectoryIsExcludedFromBackup() throws {
        makeStore().save(makeEntry())
        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }

    // MARK: - One folder per account

    private let accountA = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
    private let accountB = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!

    private let serverA = "https://docs.example.org"
    private let serverB = "https://docs.example.net:8443"

    /// The account-and-server-scoped store production builds, bound to `server`.
    private func accountStore(_ defaults: UserDefaults, server: String? = nil) -> DocumentContentCacheStore {
        DocumentContentCacheStore(root: directory, serverOrigin: server ?? serverA, userDefaults: defaults)
    }

    private func makeDefaults(signedIn account: UUID?) -> UserDefaults {
        let suiteName = "DocumentContentCacheStoreTests.\(UUID().uuidString)"
        suiteNames.append(suiteName)
        let defaults = UserDefaults(suiteName: suiteName)!
        SignedInUserStore(userDefaults: defaults).remember(account)
        return defaults
    }

    private func signIn(_ account: UUID?, in defaults: UserDefaults) {
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.clear()
        signedIn.remember(account)
    }

    /// One long-lived instance, as the coordinator and screens that survive a re-login hold.
    func testEachAccountReadsOnlyItsOwnBodiesAcrossAnAccountChange() {
        let defaults = makeDefaults(signedIn: accountA)
        let store = accountStore(defaults)
        store.save(makeEntry(markdown: "# A's"))
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent(
                    "\(accountA.uuidString.lowercased())/\(replicaDigest(Data(serverA.utf8)))/"
                        + "\(documentID.uuidString.lowercased()).json"
                ).path))

        signIn(accountB, in: defaults)
        XCTAssertNil(store.content(for: documentID))
        XCTAssertTrue(store.allContents().isEmpty)
        XCTAssertTrue(store.allContentsReader()().isEmpty)
        store.save(makeEntry(markdown: "# B's"))
        XCTAssertEqual(store.content(for: documentID)?.markdown, "# B's")

        signIn(accountA, in: defaults)
        XCTAssertEqual(store.content(for: documentID)?.markdown, "# A's", "nothing was wiped or overwritten")
    }

    func testWithNoKnownAccountNothingIsReadOrWritten() {
        let defaults = makeDefaults(signedIn: accountA)
        let store = accountStore(defaults)
        store.save(makeEntry(id: UUID(uuidString: "22222222-2222-4222-8222-222222222222")!))

        signIn(nil, in: defaults)
        store.save(makeEntry())
        XCTAssertNil(store.content(for: documentID))
        XCTAssertTrue(store.allContents().isEmpty)
        XCTAssertTrue(store.allContentsReader()().isEmpty)

        signIn(accountA, in: defaults)
        XCTAssertNil(store.content(for: documentID), "the unknown-account save wrote nothing")
        XCTAssertEqual(store.allContents().count, 1)
    }

    func testRemoveAllRemovesEveryAccountsBodies() {
        let defaults = makeDefaults(signedIn: accountA)
        let store = accountStore(defaults)
        store.save(makeEntry())
        signIn(accountB, in: defaults)
        store.save(makeEntry())

        store.removeAll()

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    func testEarlierFlatBodiesMoveIntoTheAccountSignedInAtTheFirstLaunchOnly() {
        DocumentContentCacheStore(directory: directory).save(makeEntry(markdown: "# Earlier"))
        let defaults = makeDefaults(signedIn: accountA)

        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder(root: directory, userDefaults: defaults)

        XCTAssertEqual(earlierBody(of: accountA), "# Earlier")
        signIn(accountB, in: defaults)
        let olderBuild = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        DocumentContentCacheStore(directory: directory).save(makeEntry(id: olderBuild))
        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder(root: directory, userDefaults: defaults)
        XCTAssertFalse(earlierBodyExists(of: accountB), "A's body is not B's")
        XCTAssertFalse(
            earlierBodyExists(of: accountB, id: olderBuild), "moved once: a later flat file is never claimed")
    }

    func testEarlierFlatBodiesAreDeletedWhenNoAccountIsKnownAtTheFirstLaunch() {
        DocumentContentCacheStore(directory: directory).save(makeEntry())
        let defaults = makeDefaults(signedIn: nil)

        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder(root: directory, userDefaults: defaults)

        signIn(accountA, in: defaults)
        XCTAssertNil(accountStore(defaults).content(for: documentID))
        XCTAssertFalse(
            FileManager.default.fileExists(
                atPath: directory.appendingPathComponent("\(documentID.uuidString.lowercased()).json").path))
    }

    /// A first launch that cannot list the cache or move a body leaves the move unfinished, and
    /// the next launch tries again; a launch with no cache at all has nothing to move and is done.
    func testAFailedMoveIntoTheAccountFolderIsRetriedAtTheNextLaunch() throws {
        let defaults = makeDefaults(signedIn: accountA)
        // A file where the cache folder goes: it cannot be listed.
        XCTAssertTrue(FileManager.default.createFile(atPath: directory.path, contents: Data()))
        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder(root: directory, userDefaults: defaults)
        try FileManager.default.removeItem(at: directory)
        DocumentContentCacheStore(directory: directory).save(makeEntry(markdown: "# Earlier"))
        // A file where the account's folder goes: nothing can be moved into it.
        let blocker = directory.appendingPathComponent(accountA.uuidString.lowercased())
        XCTAssertTrue(FileManager.default.createFile(atPath: blocker.path, contents: Data()))
        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder(root: directory, userDefaults: defaults)
        let flat = directory.appendingPathComponent("\(documentID.uuidString.lowercased()).json")
        XCTAssertTrue(FileManager.default.fileExists(atPath: flat.path), "still flat")

        try FileManager.default.removeItem(at: blocker)
        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder(root: directory, userDefaults: defaults)
        XCTAssertTrue(earlierBodyExists(of: accountA))

        let noCache = makeDefaults(signedIn: accountA)
        try FileManager.default.removeItem(at: directory)
        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder(root: directory, userDefaults: noCache)
        DocumentContentCacheStore(directory: directory).save(makeEntry())
        DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder(root: directory, userDefaults: noCache)
        XCTAssertFalse(earlierBodyExists(of: accountA), "done at the launch with no cache")
    }

    /// A response that lands after another account signed in is written nowhere.
    func testABodyFetchedUnderAnotherSessionIsNotWritten() {
        let defaults = makeDefaults(signedIn: accountA)
        let store = accountStore(defaults)
        let fetchedUnder = SignedInUserStore(userDefaults: defaults).session

        signIn(accountB, in: defaults)
        store.save(makeEntry(markdown: "# A's"), during: fetchedUnder)
        XCTAssertNil(store.content(for: documentID), "not into B's folder")

        signIn(accountA, in: defaults)
        store.save(makeEntry(markdown: "# A's"), during: fetchedUnder)
        XCTAssertEqual(
            store.content(for: documentID)?.markdown, "# A's",
            "the same account re-logging in is still the session it was fetched under")
    }

    // MARK: - One folder per server

    /// The same account and page id on another server: the body cached from one is never shown
    /// on the other.
    func testAPageCachedOnOneServerIsNotShownOnAnotherForTheSameAccount() {
        let defaults = makeDefaults(signedIn: accountA)
        accountStore(defaults, server: serverA).save(makeEntry(markdown: "# Server A's"))

        let other = accountStore(defaults, server: serverB)
        XCTAssertNil(other.content(for: documentID), "server A's body is not server B's page")
        XCTAssertTrue(other.allContents().isEmpty)
        XCTAssertTrue(other.allContentsReader()().isEmpty)
    }

    func testTheSamePageOnTwoServersKeepsTwoEntries() {
        let defaults = makeDefaults(signedIn: accountA)
        let storeA = accountStore(defaults, server: serverA)
        let storeB = accountStore(defaults, server: serverB)
        storeA.save(makeEntry(markdown: "# Server A's"))
        storeB.save(makeEntry(markdown: "# Server B's"))

        XCTAssertEqual(storeA.content(for: documentID)?.markdown, "# Server A's")
        XCTAssertEqual(storeB.content(for: documentID)?.markdown, "# Server B's")
        storeB.remove(documentID: documentID)
        XCTAssertEqual(storeA.content(for: documentID)?.markdown, "# Server A's", "removing one keeps the other")
    }

    /// An origin too long to fit a file name, encoded, still gets a folder of its own.
    func testAStoreBoundToAVeryLongOriginStillCaches() {
        let defaults = makeDefaults(signedIn: accountA)
        let long = "https://\(String(repeating: "a", count: 240)).example.org"
        let store = accountStore(defaults, server: long)

        store.save(makeEntry(markdown: "# Long"))

        XCTAssertEqual(store.content(for: documentID)?.markdown, "# Long")
        XCTAssertNil(accountStore(defaults, server: serverA).content(for: documentID))
    }

    func testAStoreBoundToNoServerReadsAndWritesNothing() {
        let defaults = makeDefaults(signedIn: accountA)
        let store = DocumentContentCacheStore(root: directory, serverOrigin: "", userDefaults: defaults)
        store.save(makeEntry())
        XCTAssertNil(store.content(for: documentID))
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }

    /// A body an earlier build cached in an account's folder, before servers were recorded.
    private func saveEarlierBody(of account: UUID, id: UUID? = nil, markdown: String = "# Earlier") {
        DocumentContentCacheStore(directory: directory.appendingPathComponent(account.uuidString.lowercased()))
            .save(makeEntry(id: id, markdown: markdown))
    }

    /// The markdown of the body loose in `account`'s folder, if any.
    private func earlierBody(of account: UUID, id: UUID? = nil) -> String? {
        DocumentContentCacheStore(directory: directory.appendingPathComponent(account.uuidString.lowercased()))
            .content(for: id ?? documentID)?.markdown
    }

    private func earlierBodyExists(of account: UUID, id: UUID? = nil) -> Bool {
        FileManager.default.fileExists(
            atPath: directory.appendingPathComponent(
                "\(account.uuidString.lowercased())/\((id ?? documentID).uuidString.lowercased()).json"
            ).path)
    }

    /// Replicas for the migration to read, isolated from the app's own.
    private var replicaStore: ReplicaStore {
        ReplicaStore(directory: directory.appendingPathComponent("ReplicaDrafts", isDirectory: true))
    }

    private func moveEarlierBodiesIntoServerFolders(_ defaults: UserDefaults) {
        DocumentContentCacheStore.moveEarlierBodiesIntoServerFolders(
            root: directory, userDefaults: defaults, replicaStore: replicaStore)
    }

    /// A native replica of `account`'s page on `server`, with an edit not yet sent.
    private func saveDirtyReplica(of account: UUID, id: UUID? = nil, server: String) throws {
        let scope = ReplicaScope(serverOrigin: server, ownerUserID: account, org: "docs", documentID: id ?? documentID)
        let manifest = try replicaStore.create(for: scope, checkpoint: Data([0, 0]))
        try replicaStore.append(
            Data([1]), for: scope, commandID: UUID(), baseRevision: manifest.revision, origin: .local)
    }

    private func saveDraft(of account: UUID, id: UUID? = nil, server: String?, in defaults: UserDefaults) {
        PendingDraftStore(userDefaults: defaults).save(
            PendingDraft(
                documentID: id ?? documentID, title: "Doc", markdown: "# Edited", updatedAt: Date(),
                ownerUserID: account, serverOrigin: server))
    }

    /// The same account id on two servers: signed in to B after an older build cached A's page,
    /// the body cannot be told apart from B's, so with no unsent work to name its server it
    /// re-downloads rather than being shown on B. Only its own unsent work files it.
    func testTheSignedInAccountsEarlierBodyGoesOnlyWhereItsUnsentWorkNames() {
        let drafted = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        saveEarlierBody(of: accountA, markdown: "# Server A's")
        saveEarlierBody(of: accountA, id: drafted, markdown: "# Drafted on A")
        let defaults = makeDefaults(signedIn: accountA)
        // Signed in to B now: a move that filed loose bodies by the stored server would show A's on B.
        defaults.set(URL(string: serverB), forKey: "dev.llun.Schrift.serverURL")
        saveDraft(of: accountA, id: drafted, server: serverA, in: defaults)

        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertNil(accountStore(defaults, server: serverB).content(for: documentID), "not shown on B")
        XCTAssertFalse(earlierBodyExists(of: accountA), "deleted, to re-download")
        XCTAssertEqual(accountStore(defaults, server: serverA).content(for: drafted)?.markdown, "# Drafted on A")
        XCTAssertNil(accountStore(defaults, server: serverB).content(for: drafted))
    }

    /// Another account's bodies may have been cached on another server, and any account's need
    /// unsent work naming a server: without it they re-download.
    func testEarlierBodiesThatCannotBeTiedToAServerAreDeleted() {
        saveEarlierBody(of: accountA)
        saveEarlierBody(of: accountB)
        let defaults = makeDefaults(signedIn: accountA)

        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertFalse(earlierBodyExists(of: accountA))
        XCTAssertFalse(earlierBodyExists(of: accountB))
        XCTAssertNil(accountStore(defaults).content(for: documentID))
        signIn(accountB, in: defaults)
        XCTAssertNil(accountStore(defaults).content(for: documentID))
    }

    func testTheMoveRunsOnceItSucceeds() {
        let defaults = makeDefaults(signedIn: accountA)
        moveEarlierBodiesIntoServerFolders(defaults)
        saveEarlierBody(of: accountA)
        saveDraft(of: accountA, server: serverA, in: defaults)

        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertTrue(earlierBodyExists(of: accountA), "placed once, at the first launch")
    }

    /// A move that fails leaves the run unfinished: the next launch tries again, and finds only
    /// what is still loose.
    func testAFailedMoveIsRetriedAtTheNextLaunch() throws {
        let moved = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        saveEarlierBody(of: accountA)
        saveEarlierBody(of: accountA, id: moved, markdown: "# To B")
        let defaults = makeDefaults(signedIn: accountA)
        saveDraft(of: accountA, server: serverA, in: defaults)
        saveDraft(of: accountA, id: moved, server: serverB, in: defaults)
        // A file where server A's folder goes: nothing can be moved into it.
        let blocker = directory.appendingPathComponent(
            "\(accountA.uuidString.lowercased())/\(replicaDigest(Data(serverA.utf8)))")
        XCTAssertTrue(FileManager.default.createFile(atPath: blocker.path, contents: Data()))

        moveEarlierBodiesIntoServerFolders(defaults)
        XCTAssertTrue(earlierBodyExists(of: accountA), "still loose")
        XCTAssertEqual(accountStore(defaults, server: serverB).content(for: moved)?.markdown, "# To B")

        try FileManager.default.removeItem(at: blocker)
        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertEqual(accountStore(defaults, server: serverA).content(for: documentID)?.markdown, "# Earlier")
        XCTAssertEqual(accountStore(defaults, server: serverB).content(for: moved)?.markdown, "# To B")
    }

    /// A draft on one server and a queued deletion on another for the same account and page: the
    /// body goes where the deletion is, whose undo revives the page from it. The draft holds its
    /// own text.
    func testAnEarlierBodyGoesToItsQueuedDeletionsServerOverAnotherServersDraft() {
        saveEarlierBody(of: accountA)
        let defaults = makeDefaults(signedIn: accountA)
        saveDraft(of: accountA, server: serverB, in: defaults)
        PendingDocumentDeleteStore(userDefaults: defaults).save(
            PendingDocumentDelete(
                documentID: documentID, requestedAt: Date(), serverOrigin: serverA, ownerUserID: accountA))

        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertEqual(accountStore(defaults, server: serverA).content(for: documentID)?.markdown, "# Earlier")
        XCTAssertNil(accountStore(defaults, server: serverB).content(for: documentID))
    }

    /// A native replica with edits not yet sent is unsent work too: the body goes to its server.
    func testAnEarlierBodyFollowsADirtyReplicaToItsServer() throws {
        saveEarlierBody(of: accountA)
        let defaults = makeDefaults(signedIn: nil)
        try saveDirtyReplica(of: accountA, server: serverB)

        moveEarlierBodiesIntoServerFolders(defaults)

        signIn(accountA, in: defaults)
        XCTAssertEqual(accountStore(defaults, server: serverB).content(for: documentID)?.markdown, "# Earlier")
    }

    /// A replica folder that does not read may hold anyone's unsent work: bodies are kept.
    func testAnUnreadableReplicaKeepsEarlierBodies() throws {
        saveEarlierBody(of: accountA)
        let defaults = makeDefaults(signedIn: accountA)
        let damaged = directory.appendingPathComponent("ReplicaDrafts/damaged", isDirectory: true)
        try FileManager.default.createDirectory(at: damaged, withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: damaged.appendingPathComponent("manifest.json"))

        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertTrue(earlierBodyExists(of: accountA))
    }

    /// A replica folder that exists but cannot be listed may hold anyone's unsent work: bodies
    /// are kept.
    func testAnUnlistableReplicaFolderKeepsEarlierBodies() throws {
        saveEarlierBody(of: accountA)
        let defaults = makeDefaults(signedIn: accountA)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A file where the replica folder goes: it exists but cannot be listed.
        XCTAssertTrue(
            FileManager.default.createFile(
                atPath: directory.appendingPathComponent("ReplicaDrafts").path, contents: Data()))

        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertTrue(earlierBodyExists(of: accountA))
    }

    /// Bodies kept only because a pending store did not read leave the run unfinished: once the
    /// store reads, the next launch deletes what no unsent work names and files what it names.
    func testBodiesKeptOverAnUnreadableStoreAreRetriedOnceItReads() {
        let drafted = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        saveEarlierBody(of: accountA)
        saveEarlierBody(of: accountA, id: drafted, markdown: "# Drafted on A")
        let defaults = makeDefaults(signedIn: accountA)
        defaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.pendingDeletes")

        moveEarlierBodiesIntoServerFolders(defaults)
        XCTAssertTrue(earlierBodyExists(of: accountA), "kept: the unreadable store may name it")
        XCTAssertEqual(earlierBody(of: accountA, id: drafted), "# Drafted on A")

        defaults.removeObject(forKey: "dev.llun.Schrift.pendingDeletes")
        saveDraft(of: accountA, id: drafted, server: serverA, in: defaults)
        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertFalse(earlierBodyExists(of: accountA), "deleted at the retry, to re-download")
        XCTAssertEqual(accountStore(defaults, server: serverA).content(for: drafted)?.markdown, "# Drafted on A")
    }

    /// Bodies kept only because readable unsent work names them without a server finish the run:
    /// `fileLooseBodies` files them, and the launch move is not repeated.
    func testBodiesKeptForKnownUnsentWorkFinishTheRun() {
        saveEarlierBody(of: accountA)
        let defaults = makeDefaults(signedIn: accountA)
        saveDraft(of: accountA, server: nil, in: defaults)
        moveEarlierBodiesIntoServerFolders(defaults)
        XCTAssertTrue(earlierBodyExists(of: accountA), "its draft, waiting for a server, names it")

        defaults.removeObject(forKey: "dev.llun.Schrift.pendingDrafts")
        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertTrue(earlierBodyExists(of: accountA), "the run was done: not repeated")
    }

    /// After a downgrade and re-upgrade a loose body can be newer than the server folder's copy:
    /// of the two, the one written later is kept.
    func testFilingAPageTheServerAlreadyCachesKeepsTheLaterWrittenCopy() throws {
        let older = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        saveEarlierBody(of: accountA, markdown: "# Loose, newer")
        saveEarlierBody(of: accountA, id: older, markdown: "# Loose, older")
        let defaults = makeDefaults(signedIn: accountA)
        saveDraft(of: accountA, server: serverA, in: defaults)
        saveDraft(of: accountA, id: older, server: serverA, in: defaults)
        let store = accountStore(defaults, server: serverA)
        store.save(makeEntry(markdown: "# Server A's, older"))
        store.save(makeEntry(id: older, markdown: "# Server A's, newer"))
        let account = directory.appendingPathComponent(accountA.uuidString.lowercased())
        let server = account.appendingPathComponent(replicaDigest(Data(serverA.utf8)))
        for (folder, id, seconds) in [
            (account, documentID, 2_000.0), (server, documentID, 1_000), (account, older, 1_000),
            (server, older, 2_000),
        ] {
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: seconds)],
                ofItemAtPath: folder.appendingPathComponent("\(id.uuidString.lowercased()).json").path)
        }

        store.fileLooseBodies(of: accountA, replicaStore: replicaStore)

        XCTAssertEqual(store.content(for: documentID)?.markdown, "# Loose, newer")
        XCTAssertEqual(store.content(for: older)?.markdown, "# Server A's, newer")
        XCTAssertFalse(earlierBodyExists(of: accountA))
        XCTAssertFalse(earlierBodyExists(of: accountA, id: older))
    }

    /// A body left loose is filed when the account's server names it and its unsent work now
    /// names that server; the rest stay loose, and nothing is deleted but a loose copy of a page
    /// the server already caches.
    func testFilingLooseBodiesMovesOnlyThoseItsUnsentWorkNamesForThisServer() {
        let elsewhere = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let unnamed = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let cached = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        saveEarlierBody(of: accountA)
        saveEarlierBody(of: accountA, id: elsewhere)
        saveEarlierBody(of: accountA, id: unnamed)
        saveEarlierBody(of: accountA, id: cached, markdown: "# Loose")
        let defaults = makeDefaults(signedIn: accountA)
        saveDraft(of: accountA, server: serverA, in: defaults)
        saveDraft(of: accountA, id: elsewhere, server: serverB, in: defaults)
        saveDraft(of: accountA, id: cached, server: serverA, in: defaults)
        let store = accountStore(defaults, server: serverA)
        store.save(makeEntry(id: cached, markdown: "# Server A's"))

        store.fileLooseBodies(of: accountA, replicaStore: replicaStore)

        XCTAssertEqual(store.content(for: documentID)?.markdown, "# Earlier")
        XCTAssertFalse(earlierBodyExists(of: accountA))
        XCTAssertTrue(earlierBodyExists(of: accountA, id: elsewhere), "another server's work names it")
        XCTAssertTrue(earlierBodyExists(of: accountA, id: unnamed), "kept: never deleted here")
        XCTAssertEqual(store.content(for: cached)?.markdown, "# Server A's", "this server's copy stays")
        XCTAssertFalse(earlierBodyExists(of: accountA, id: cached), "the loose copy goes")
    }

    /// A body follows its account's unsent work on that page to the work's server: a queued
    /// deletion's undo restores it there, and a native save takes its title from it.
    func testAnEarlierBodyFollowsItsUnsentWorkToItsServer() {
        let mine = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        saveEarlierBody(of: accountA, id: mine, markdown: "# Mine")
        saveEarlierBody(of: accountB, markdown: "# Theirs")
        let defaults = makeDefaults(signedIn: accountA)
        PendingDraftStore(userDefaults: defaults).save(
            PendingDraft(
                documentID: mine, title: "Doc", markdown: "# Edited", updatedAt: Date(), ownerUserID: accountA,
                serverOrigin: serverB))
        PendingDocumentDeleteStore(userDefaults: defaults).save(
            PendingDocumentDelete(
                documentID: documentID, requestedAt: Date(), serverOrigin: serverB, ownerUserID: accountB))

        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertEqual(accountStore(defaults, server: serverB).content(for: mine)?.markdown, "# Mine")
        XCTAssertNil(
            accountStore(defaults, server: serverA).content(for: mine), "its draft's server only")
        signIn(accountB, in: defaults)
        XCTAssertEqual(accountStore(defaults, server: serverB).content(for: documentID)?.markdown, "# Theirs")
    }

    /// Unsent work names the page but no server can be named for its body (signed out, work on
    /// two servers and no queued deletion, or a pending store that does not decode): it is kept
    /// where it is, shown on no server, rather than deleted.
    func testAnEarlierBodyUnsentWorkNamesIsKeptWhenNoServerCanBeNamed() throws {
        let twoServers = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
        let unknownWork = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!
        saveEarlierBody(of: accountA)
        saveEarlierBody(of: accountA, id: twoServers)
        let defaults = makeDefaults(signedIn: accountA)
        PendingDraftStore(userDefaults: defaults).save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Waiting", updatedAt: Date(), ownerUserID: accountA))
        PendingDraftStore(userDefaults: defaults).save(
            PendingDraft(
                documentID: twoServers, title: "Doc", markdown: "# On A", updatedAt: Date(), ownerUserID: accountA,
                serverOrigin: serverA))
        try saveDirtyReplica(of: accountA, id: twoServers, server: serverB)
        signIn(nil, in: defaults)

        moveEarlierBodiesIntoServerFolders(defaults)

        XCTAssertTrue(earlierBodyExists(of: accountA), "its draft, waiting for a server, names it")
        XCTAssertTrue(earlierBodyExists(of: accountA, id: twoServers), "work on two servers names it")
        signIn(accountA, in: defaults)
        XCTAssertNil(accountStore(defaults, server: serverA).content(for: twoServers), "and it is shown on neither")
        XCTAssertNil(accountStore(defaults, server: serverB).content(for: twoServers))

        saveEarlierBody(of: accountB, id: unknownWork)
        let unreadable = makeDefaults(signedIn: accountA)
        unreadable.set(Data("not json".utf8), forKey: "dev.llun.Schrift.pendingDeletes")
        moveEarlierBodiesIntoServerFolders(unreadable)
        XCTAssertTrue(earlierBodyExists(of: accountB, id: unknownWork), "unsent work that cannot be read may name it")
    }

    func testTheRootIsExcludedFromBackupToo() throws {
        let defaults = makeDefaults(signedIn: accountA)
        accountStore(defaults).save(makeEntry())
        let values = try directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        XCTAssertEqual(values.isExcludedFromBackup, true)
    }
}
