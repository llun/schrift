import XCTest

@testable import Schrift
@testable import SchriftCore

final class PendingDraftStoreTests: XCTestCase {
    private let owner = UUID(uuidString: "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa")!
    private let otherAccount = UUID(uuidString: "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")!

    /// Signed in as `owner`: drafts are shown only to the account they belong to.
    private func makeStore() -> (PendingDraftStore, UserDefaults) {
        let suiteName = "PendingDraftStoreTests.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        SignedInUserStore(userDefaults: userDefaults).remember(owner)
        return (PendingDraftStore(userDefaults: userDefaults), userDefaults)
    }

    private func makeDraft(
        id: String = "11111111-1111-4111-8111-111111111111",
        markdown: String = "# Draft",
        updatedAt: Date = Date(timeIntervalSince1970: 1_000)
    ) -> PendingDraft {
        PendingDraft(
            documentID: UUID(uuidString: id)!, title: "Doc", markdown: markdown, updatedAt: updatedAt,
            ownerUserID: owner)
    }

    private func signIn(_ account: UUID?, in defaults: UserDefaults) {
        let signedIn = SignedInUserStore(userDefaults: defaults)
        signedIn.clear()
        signedIn.remember(account)
    }

    func testDraftIsNilWhenNothingStored() {
        let (store, _) = makeStore()

        XCTAssertNil(store.draft(for: UUID()))
        XCTAssertTrue(store.allDrafts().isEmpty)
    }

    func testSaveAndLoadRoundTrips() {
        let (store, _) = makeStore()
        let draft = makeDraft()

        store.save(draft)

        XCTAssertEqual(store.draft(for: draft.documentID), draft)
    }

    func testSavingAgainReplacesTheDraftForThatDocument() {
        let (store, _) = makeStore()
        store.save(makeDraft(markdown: "old"))
        let newer = makeDraft(markdown: "new", updatedAt: Date(timeIntervalSince1970: 2_000))

        store.save(newer)

        XCTAssertEqual(store.draft(for: newer.documentID), newer)
        XCTAssertEqual(store.allDrafts().count, 1)
    }

    func testRemoveDeletesOnlyThatDocument() {
        let (store, _) = makeStore()
        let first = makeDraft(id: "11111111-1111-4111-8111-111111111111")
        let second = makeDraft(id: "22222222-2222-4222-8222-222222222222")
        store.save(first)
        store.save(second)

        store.remove(documentID: first.documentID)

        XCTAssertNil(store.draft(for: first.documentID))
        XCTAssertEqual(store.draft(for: second.documentID), second)
    }

    func testAllDraftsAreSortedOldestFirst() {
        let (store, _) = makeStore()
        let older = makeDraft(id: "11111111-1111-4111-8111-111111111111", updatedAt: Date(timeIntervalSince1970: 100))
        let newer = makeDraft(id: "22222222-2222-4222-8222-222222222222", updatedAt: Date(timeIntervalSince1970: 200))
        store.save(newer)
        store.save(older)

        XCTAssertEqual(store.allDrafts(), [older, newer])
    }

    func testCorruptDataIsTreatedAsEmpty() {
        let (store, userDefaults) = makeStore()
        userDefaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.pendingDrafts")

        XCTAssertNil(store.draft(for: UUID()))
        XCTAssertTrue(store.allDrafts().isEmpty)
    }

    func testDraftWithBaselineRoundTrips() {
        let (store, _) = makeStore()
        let draft = PendingDraft(
            documentID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            title: "Doc",
            markdown: "# Draft",
            updatedAt: Date(timeIntervalSince1970: 1_000),
            baseline: DraftBaseline(
                serverUpdatedAt: Date(timeIntervalSince1970: 900), markdown: "# Server", title: "Server Doc"),
            lastPushedMarkdown: "# Pushed",
            // Safety-critical: this is what makes an unanswered conflict hold survive a relaunch.
            conflictServerUpdatedAt: Date(timeIntervalSince1970: 1_500),
            ownerUserID: owner)

        store.save(draft)

        let loaded = store.draft(for: draft.documentID)
        XCTAssertEqual(loaded, draft)
        XCTAssertEqual(loaded?.baseline?.serverUpdatedAt, Date(timeIntervalSince1970: 900))
        XCTAssertEqual(loaded?.baseline?.markdown, "# Server")
        XCTAssertEqual(loaded?.baseline?.title, "Server Doc")
        XCTAssertEqual(loaded?.lastPushedMarkdown, "# Pushed")
        XCTAssertEqual(loaded?.conflictServerUpdatedAt, Date(timeIntervalSince1970: 1_500))
    }

    /// A draft written before `DraftBaseline` carried a **title** must still load through the
    /// real store — a baseline that failed to decode would take the whole draft with it, and a
    /// draft is unsaved work. The title decodes as nil, which keeps the title rule inert and the
    /// draft's behavior exactly as it was.
    func testLegacyBaselineWithoutATitleDecodesWithTheDraftIntact() {
        let (store, userDefaults) = makeStore()
        let documentID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        // Verbatim shape of a draft persisted by a build with baseline but no title (dates are
        // millisecondsSince1970, per the store).
        let legacy = """
            {"\(documentID.uuidString)":{"documentID":"\(documentID.uuidString)","title":"Doc",\
            "markdown":"# Offline edit","updatedAt":1000000,\
            "baseline":{"serverUpdatedAt":900000,"markdown":"# Server"}}}
            """
        userDefaults.set(Data(legacy.utf8), forKey: "dev.llun.Schrift.pendingDrafts")
        store.assignOwnersToEarlierDrafts()

        let loaded = store.draft(for: documentID)

        XCTAssertEqual(loaded?.markdown, "# Offline edit", "the unsaved work still loads")
        XCTAssertEqual(loaded?.title, "Doc")
        XCTAssertEqual(loaded?.baseline?.markdown, "# Server")
        XCTAssertEqual(loaded?.baseline?.serverUpdatedAt, Date(timeIntervalSince1970: 900))
        XCTAssertNil(loaded?.baseline?.title, "unknown — never a rename to adopt or conflict over")
    }

    /// A draft persisted by a build predating the baseline fields must still decode
    /// — with the new fields nil, which routes it to the tolerance rule.
    func testLegacyDraftWithoutBaselineDecodesWithNilFields() {
        let (store, userDefaults) = makeStore()
        let id = "11111111-1111-4111-8111-111111111111"
        // updatedAt is encoded as millisecondsSince1970 (matching the store).
        let legacyJSON = """
            {"\(id)": {"documentID": "\(id)", "title": "Doc", "markdown": "# Legacy", "updatedAt": 1000000}}
            """
        userDefaults.set(Data(legacyJSON.utf8), forKey: "dev.llun.Schrift.pendingDrafts")
        store.assignOwnersToEarlierDrafts()

        let draft = store.draft(for: UUID(uuidString: id)!)
        XCTAssertEqual(draft?.markdown, "# Legacy")
        XCTAssertEqual(draft?.updatedAt, Date(timeIntervalSince1970: 1_000))
        XCTAssertNil(draft?.baseline)
        XCTAssertNil(draft?.lastPushedMarkdown)
        XCTAssertNil(draft?.conflictServerUpdatedAt, "a pre-conflict-feature draft decodes with no hold")
    }

    // MARK: - Memoized decode

    /// Production builds more than one store over `.standard`, and the decode is memoized: a
    /// write through either instance must be what the other reads next, never a remembered copy.
    func testTwoInstancesOnTheSameDefaultsSeeEachOthersWrites() {
        let (first, userDefaults) = makeStore()
        let second = PendingDraftStore(userDefaults: userDefaults)
        let draft = makeDraft()
        XCTAssertNil(second.draft(for: draft.documentID), "primes the second instance's read")

        first.save(draft)
        XCTAssertEqual(second.draft(for: draft.documentID), draft)

        let newer = makeDraft(markdown: "newer", updatedAt: Date(timeIntervalSince1970: 2_000))
        second.save(newer)
        XCTAssertEqual(first.draft(for: draft.documentID), newer)

        second.remove(documentID: draft.documentID)
        XCTAssertNil(first.draft(for: draft.documentID))
        XCTAssertTrue(first.allDrafts().isEmpty)
    }

    /// The memo is shared across every `UserDefaults`, keyed on the bytes it decoded — so two
    /// suites (two accounts' worth of tests, or two tests in a row) never read each other's drafts.
    func testStoresOnDifferentDefaultsDoNotShareDrafts() {
        let (first, _) = makeStore()
        let (second, _) = makeStore()
        let draft = makeDraft()

        first.save(draft)

        XCTAssertEqual(first.draft(for: draft.documentID), draft)
        XCTAssertNil(second.draft(for: draft.documentID))
        XCTAssertEqual(first.draft(for: draft.documentID), draft, "reading the other suite evicts nothing")
    }

    func testCorruptionAfterAMemoizedReadSurvivesNextWriteAndRelaunch() {
        let (store, userDefaults) = makeStore()
        let draft = makeDraft()
        store.save(draft)
        XCTAssertEqual(store.draft(for: draft.documentID), draft)
        XCTAssertFalse(store.holdsUnreadableData)

        userDefaults.set(Data("not json".utf8), forKey: "dev.llun.Schrift.pendingDrafts")

        XCTAssertTrue(store.holdsUnreadableData, "unknown, not absent")
        XCTAssertNil(store.draft(for: draft.documentID))
        XCTAssertTrue(store.holdsUnreadableData, "a repeated read does not clear it")

        let other = makeDraft(id: "22222222-2222-4222-8222-222222222222")
        store.save(other)

        XCTAssertTrue(store.holdsUnreadableData)
        XCTAssertEqual(userDefaults.data(forKey: "dev.llun.Schrift.pendingDrafts.unreadable"), Data("not json".utf8))
        XCTAssertTrue(PendingDraftStore(userDefaults: userDefaults).holdsUnreadableData)
        XCTAssertEqual(store.allDrafts(), [other])
    }

    func testRemoveAlsoQuarantinesAndRepeatedCorruptionPreservesEveryDistinctBlob() {
        let (store, defaults) = makeStore()
        let first = Data("first damaged blob".utf8)
        let second = Data("second damaged blob".utf8)
        defaults.set(first, forKey: "dev.llun.Schrift.pendingDrafts")
        store.remove(documentID: UUID())
        defaults.set(second, forKey: "dev.llun.Schrift.pendingDrafts")
        store.save(makeDraft())
        XCTAssertEqual(defaults.data(forKey: "dev.llun.Schrift.pendingDrafts.unreadable"), first)
        XCTAssertEqual(
            defaults.array(forKey: "dev.llun.Schrift.pendingDrafts.unreadable.additional") as? [Data], [second])
        XCTAssertFalse(store.recoverQuarantinedDrafts())
        XCTAssertTrue(store.holdsUnreadableData)
        XCTAssertEqual(store.allDrafts(), [makeDraft()])
    }

    func testRecoveryAfterDecoderRepairMergesWithoutOverwritingNewerLiveWork() throws {
        let (store, defaults) = makeStore()
        let old = makeDraft(markdown: "old")
        let recovered = makeDraft(id: "22222222-2222-4222-8222-222222222222")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        // A repaired decoder can now read the quarantined blob. Inject the
        // readable recovery payload directly to model that app upgrade.
        let bytes = try encoder.encode([old.documentID.uuidString: old, recovered.documentID.uuidString: recovered])
        defaults.set(bytes, forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        let newer = makeDraft(markdown: "new", updatedAt: Date(timeIntervalSince1970: 3_000))
        store.save(newer)
        XCTAssertTrue(store.holdsUnreadableData)
        XCTAssertTrue(store.recoverQuarantinedDrafts())
        XCTAssertFalse(store.holdsUnreadableData)
        XCTAssertEqual(store.draft(for: old.documentID), newer)
        XCTAssertEqual(store.draft(for: recovered.documentID), recovered)
        XCTAssertTrue(store.recoverQuarantinedDrafts(), "a repeated recovery is harmless")
        XCTAssertFalse(PendingDraftStore(userDefaults: defaults).holdsUnreadableData)
    }

    func testRemovingThePersistentDomainAfterAMemoizedReadIsSeen() {
        let suiteName = "PendingDraftStoreTests.\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        SignedInUserStore(userDefaults: userDefaults).remember(owner)
        let store = PendingDraftStore(userDefaults: userDefaults)
        let draft = makeDraft()
        store.save(draft)
        XCTAssertEqual(store.draft(for: draft.documentID), draft)

        userDefaults.removePersistentDomain(forName: suiteName)

        XCTAssertNil(store.draft(for: draft.documentID))
        XCTAssertFalse(store.holdsUnreadableData, "no data is not unreadable data")
    }

    func testOptionalReplicaProvenanceRoundTripsAndOldDraftsStillDecode() throws {
        let (_, defaults) = makeStore()
        // A native draft belongs to its replica's server, so it is read back there.
        let store = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example")
        let old = makeDraft()
        store.save(old)
        XCTAssertNil(store.draft(for: old.documentID)?.replica)
        let scope = ReplicaScope(
            serverOrigin: "https://docs.example", ownerUserID: owner, org: "docs", documentID: old.documentID)
        let manifest = ReplicaManifest(
            formatVersion: 1, scope: scope, generation: UUID(), revision: 0,
            checkpointSequence: 0,
            checkpoint: ReplicaFile(
                name: "\(UUID().uuidString).bin", byteCount: 2, digest: replicaDigest(Data([0, 0]))),
            journal: [], outbox: [], httpAcknowledgedThrough: 0, projectionCacheVersion: 1)
        let reference = ReplicaDraftReference(manifest: manifest, markdown: old.markdown)
        let native = PendingDraft(
            documentID: old.documentID, title: old.title, markdown: old.markdown,
            updatedAt: old.updatedAt, replica: reference, ownerUserID: owner, serverOrigin: "https://docs.example")
        store.save(native)
        XCTAssertEqual(
            PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example").draft(for: old.documentID),
            native)
        XCTAssertTrue(reference.matches(markdown: old.markdown))
        XCTAssertFalse(reference.matches(markdown: "other"))
    }

    // MARK: - Account scoping

    func testADraftIsShownOnlyToTheAccountThatSavedIt() {
        let (store, defaults) = makeStore()
        let documentID = UUID()
        store.save(PendingDraft(documentID: documentID, title: "A", markdown: "# A's", updatedAt: Date()))
        XCTAssertEqual(store.draft(for: documentID)?.ownerUserID, owner, "stamped with the signed-in account")

        signIn(otherAccount, in: defaults)
        XCTAssertNil(store.draft(for: documentID), "another account never sees it")
        XCTAssertTrue(store.allDrafts().isEmpty)

        store.save(PendingDraft(documentID: documentID, title: "B", markdown: "# B's", updatedAt: Date()))
        XCTAssertEqual(store.draft(for: documentID)?.markdown, "# B's")
        store.remove(documentID: documentID)
        XCTAssertNil(store.draft(for: documentID))

        signIn(owner, in: defaults)
        XCTAssertEqual(
            store.draft(for: documentID)?.markdown, "# A's",
            "neither the other account's save nor its remove touched this draft")
    }

    func testWithNoKnownAccountNoDraftIsShownAndNoneIsReplaced() {
        let (store, defaults) = makeStore()
        let documentID = UUID()
        store.save(PendingDraft(documentID: documentID, title: "A", markdown: "# A's", updatedAt: Date()))

        signIn(nil, in: defaults)
        XCTAssertNil(store.draft(for: documentID))
        XCTAssertTrue(store.allDrafts().isEmpty)
        store.remove(documentID: documentID)
        store.save(PendingDraft(documentID: documentID, title: "?", markdown: "# Unknown", updatedAt: Date()))
        XCTAssertNil(store.draft(for: documentID), "a draft saved with no account is shown to nobody")
        XCTAssertEqual(store.allDraftsOfEveryAccount().count, 2, "but it is kept")

        signIn(owner, in: defaults)
        XCTAssertEqual(store.draft(for: documentID)?.markdown, "# A's")
        XCTAssertEqual(store.allDrafts().count, 1)
    }

    func testANativeDraftBelongsToItsReplicasAccount() throws {
        let (_, defaults) = makeStore()
        let store = PendingDraftStore(userDefaults: defaults, serverOrigin: "https://docs.example")
        let documentID = UUID()
        let scope = ReplicaScope(
            serverOrigin: "https://docs.example", ownerUserID: otherAccount, org: "docs", documentID: documentID)
        let manifest = ReplicaManifest(
            formatVersion: 1, scope: scope, generation: UUID(), revision: 0, checkpointSequence: 0,
            checkpoint: ReplicaFile(
                name: "\(UUID().uuidString).bin", byteCount: 2, digest: replicaDigest(Data([0, 0]))),
            journal: [], outbox: [], httpAcknowledgedThrough: 0, projectionCacheVersion: 1)
        store.save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Native", updatedAt: Date(),
                replica: ReplicaDraftReference(manifest: manifest, markdown: "# Native")))

        XCTAssertNil(store.draft(for: documentID))
        signIn(otherAccount, in: defaults)
        XCTAssertEqual(store.draft(for: documentID)?.ownerUserID, otherAccount)
    }

    /// An older build decodes drafts without `ownerUserID` and writes them all back without it.
    func testAnOwnerDroppedByAnOlderBuildIsReadBackFromTheKey() throws {
        let (store, defaults) = makeStore()
        let draft = makeDraft()
        store.save(draft)
        let key = "dev.llun.Schrift.pendingDrafts"
        var blob = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(defaults.data(forKey: key))) as? [String: [String: Any]])
        for entry in blob.keys { blob[entry]?["ownerUserID"] = nil }
        defaults.set(try JSONSerialization.data(withJSONObject: blob), forKey: key)

        XCTAssertEqual(store.draft(for: draft.documentID), draft)
    }

    // MARK: - Drafts from before account scoping

    private func storeLegacyDraft(_ documentID: UUID, markdown: String, in defaults: UserDefaults) throws {
        let key = "dev.llun.Schrift.pendingDrafts"
        var blob =
            defaults.data(forKey: key).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        blob[documentID.uuidString] = [
            "documentID": documentID.uuidString, "title": "Doc", "markdown": markdown, "updatedAt": 1_000_000,
        ]
        defaults.set(try JSONSerialization.data(withJSONObject: blob), forKey: key)
    }

    func testEarlierDraftsGoToTheAccountSignedInAtTheFirstLaunchOnly() throws {
        let (store, defaults) = makeStore()
        let earlier = UUID()
        try storeLegacyDraft(earlier, markdown: "# Earlier", in: defaults)
        XCTAssertNil(store.draft(for: earlier), "unowned until assigned")

        store.assignOwnersToEarlierDrafts()
        XCTAssertEqual(store.draft(for: earlier)?.markdown, "# Earlier")
        XCTAssertEqual(store.draft(for: earlier)?.ownerUserID, owner)

        signIn(otherAccount, in: defaults)
        XCTAssertNil(store.draft(for: earlier))
        let olderBuild = UUID()
        try storeLegacyDraft(olderBuild, markdown: "# Older build", in: defaults)
        PendingDraftStore(userDefaults: defaults).assignOwnersToEarlierDrafts()
        XCTAssertNil(store.draft(for: olderBuild), "assigned once: a later unowned draft is set aside")
        XCTAssertTrue(store.allDraftsOfEveryAccount().contains { $0.documentID == olderBuild }, "and kept")
    }

    func testEarlierDraftsAreSetAsideWhenNoAccountIsKnownAtTheFirstLaunch() throws {
        let (store, defaults) = makeStore()
        signIn(nil, in: defaults)
        let earlier = UUID()
        try storeLegacyDraft(earlier, markdown: "# Earlier", in: defaults)

        store.assignOwnersToEarlierDrafts()
        signIn(owner, in: defaults)
        store.assignOwnersToEarlierDrafts()

        XCTAssertNil(store.draft(for: earlier), "the next sign-in may be another account: never claimed")
        XCTAssertEqual(store.allDraftsOfEveryAccount().map(\.markdown), ["# Earlier"], "kept on disk")
    }

    // MARK: - Server scoping

    private let server = "https://docs.example.org"
    private let otherServer = "https://other.example.org"

    func testADraftIsShownOnlyOnTheServerItWasSavedFor() {
        let (_, defaults) = makeStore()
        let here = PendingDraftStore(userDefaults: defaults, serverOrigin: server)
        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)
        let draft = makeDraft()

        here.save(draft)

        XCTAssertEqual(here.draft(for: draft.documentID)?.serverOrigin, server, "stamped with the store's server")
        XCTAssertNil(there.draft(for: draft.documentID))
        XCTAssertTrue(there.allDrafts().isEmpty)
        XCTAssertTrue(there.allDraftsOnThisServer().isEmpty)
        there.remove(documentID: draft.documentID)
        XCTAssertEqual(here.draft(for: draft.documentID)?.markdown, draft.markdown, "another server's remove keeps it")
    }

    func testOneAccountsDraftsOfOnePageOnTwoServersStaySeparate() {
        let (_, defaults) = makeStore()
        let here = PendingDraftStore(userDefaults: defaults, serverOrigin: server)
        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)

        here.save(makeDraft(markdown: "# Here"))
        there.save(makeDraft(markdown: "# There"))

        XCTAssertEqual(here.draft(for: makeDraft().documentID)?.markdown, "# Here")
        XCTAssertEqual(there.draft(for: makeDraft().documentID)?.markdown, "# There")
        XCTAssertEqual(here.allDraftsOfEveryAccount().count, 2)
        here.remove(documentID: makeDraft().documentID)
        XCTAssertEqual(there.draft(for: makeDraft().documentID)?.markdown, "# There")
    }

    /// An older build decodes drafts without `serverOrigin` and writes them all back without it.
    func testAServerDroppedByAnOlderBuildIsReadBackFromTheKey() throws {
        let (_, defaults) = makeStore()
        let store = PendingDraftStore(userDefaults: defaults, serverOrigin: server)
        let draft = makeDraft()
        store.save(draft)
        let key = "dev.llun.Schrift.pendingDrafts"
        var blob = try XCTUnwrap(
            JSONSerialization.jsonObject(with: try XCTUnwrap(defaults.data(forKey: key))) as? [String: [String: Any]])
        for entry in blob.keys { blob[entry]?["serverOrigin"] = nil }
        defaults.set(try JSONSerialization.data(withJSONObject: blob), forKey: key)

        XCTAssertEqual(store.draft(for: draft.documentID)?.markdown, draft.markdown)
        XCTAssertNil(PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer).draft(for: draft.documentID))
    }

    // MARK: - Drafts from before servers were recorded

    func testEarlierDraftsGoToTheServerSignedInAtTheFirstLaunchOnly() {
        let (unbound, defaults) = makeStore()
        let earlier = makeDraft(markdown: "# Earlier")
        unbound.save(earlier)
        let here = PendingDraftStore(userDefaults: defaults, serverOrigin: server)
        XCTAssertNil(here.draft(for: earlier.documentID), "no server until assigned")

        here.assignServersToEarlierDrafts()
        XCTAssertEqual(here.draft(for: earlier.documentID)?.markdown, "# Earlier")
        XCTAssertEqual(here.draft(for: earlier.documentID)?.serverOrigin, server)

        let olderBuild = makeDraft(id: "22222222-2222-4222-8222-222222222222", markdown: "# Older build")
        unbound.save(olderBuild)
        PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer).assignServersToEarlierDrafts()
        here.assignServersToEarlierDrafts()
        XCTAssertNil(here.draft(for: olderBuild.documentID), "assigned once: a later draft with no server is set aside")
        XCTAssertNil(
            PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer).draft(for: olderBuild.documentID))
        XCTAssertTrue(here.allDraftsOfEveryAccount().contains { $0.documentID == olderBuild.documentID }, "and kept")
    }

    private func nativeDraft(
        id: UUID, server: String, markdown: String = "# Native", updatedAt: Date = Date(timeIntervalSince1970: 1_000)
    ) -> PendingDraft {
        let scope = ReplicaScope(serverOrigin: server, ownerUserID: owner, org: "docs", documentID: id)
        let manifest = ReplicaManifest(
            formatVersion: 1, scope: scope, generation: UUID(), revision: 0, checkpointSequence: 0,
            checkpoint: ReplicaFile(
                name: "\(UUID().uuidString).bin", byteCount: 2, digest: replicaDigest(Data([0, 0]))),
            journal: [], outbox: [], httpAcknowledgedThrough: 0, projectionCacheVersion: 1)
        return PendingDraft(
            documentID: id, title: "Doc", markdown: markdown, updatedAt: updatedAt,
            replica: ReplicaDraftReference(manifest: manifest, markdown: markdown))
    }

    /// Writes drafts exactly as an earlier build left them: under the given keys, with no server.
    private func writeEarlierBlob(_ drafts: [String: PendingDraft], in defaults: UserDefaults) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        defaults.set(try encoder.encode(drafts), forKey: "dev.llun.Schrift.pendingDrafts")
    }

    /// Signed out at the first launch: the stored server is still the last one a sign-in was
    /// confirmed for, so a draft no account can be named for goes to it, and a native draft to its
    /// replica's server.
    func testEarlierDraftsGoToTheStoredServerWhenNobodyIsSignedInAtTheFirstLaunch() throws {
        let (unbound, defaults) = makeStore()
        let nobodys = UUID()
        try writeEarlierBlob(
            [
                nobodys.uuidString: PendingDraft(
                    documentID: nobodys, title: "Doc", markdown: "# Nobody's", updatedAt: Date())
            ],
            in: defaults)
        let nativeID = UUID()
        unbound.save(nativeDraft(id: nativeID, server: otherServer))
        signIn(nil, in: defaults)
        let here = PendingDraftStore(userDefaults: defaults, serverOrigin: server)

        here.assignServersToEarlierDrafts()

        XCTAssertEqual(here.allDraftsOnThisServer().map(\.markdown), ["# Nobody's"])
        signIn(owner, in: defaults)
        XCTAssertEqual(
            PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer).draft(for: nativeID)?.markdown,
            "# Native", "a native draft's replica names its server")
    }

    /// With no account known at the first launch (even a session whose account an unconfirmed
    /// handover just forgot), an owned draft may have been written on another server: it waits,
    /// rather than be stamped with the stored server and stranded, until its own server names it.
    func testWithNoAccountKnownOwnedEarlierDraftsWaitForTheirOwnServer() throws {
        let (_, defaults) = makeStore()
        let theirs = UUID()
        try writeEarlierBlob(
            [
                "\(otherAccount.uuidString)|\(theirs.uuidString)": ownedDraft(
                    theirs, by: otherAccount, markdown: "# Theirs")
            ],
            in: defaults)
        signIn(nil, in: defaults)

        onThisServer(defaults).assignServersToEarlierDrafts()
        signIn(otherAccount, in: defaults)

        XCTAssertNil(onThisServer(defaults).draft(for: theirs), "not the stored server's")
        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)
        there.assignServerToDraftsOf(otherAccount)
        XCTAssertEqual(there.draft(for: theirs)?.markdown, "# Theirs", "filed once its server names the account")
    }

    func testEarlierDraftsKeepNoServerOnlyWhenNoServerWasEverStored() {
        let (unbound, defaults) = makeStore()
        let earlier = makeDraft(markdown: "# Earlier")
        unbound.save(earlier)

        unbound.assignServersToEarlierDrafts()

        XCTAssertNil(onThisServer(defaults).draft(for: earlier.documentID), "no server to give it: set aside")
        XCTAssertEqual(unbound.allDraftsOfEveryAccount().map(\.markdown), ["# Earlier"], "and kept")
    }

    private func onThisServer(_ defaults: UserDefaults) -> PendingDraftStore {
        PendingDraftStore(userDefaults: defaults, serverOrigin: server)
    }

    /// A draft of a local create belongs where the create was minted, whatever server was stored
    /// last: under its local id, and under the id the server gave it once posted.
    func testAnEarlierDraftOfALocalCreateGoesToTheCreatesServer() throws {
        let (unbound, defaults) = makeStore()
        let local = makeDraft(id: "33333333-3333-4333-8333-333333333333", markdown: "# Local")
        let posted = makeDraft(id: "44444444-4444-4444-8444-444444444444", markdown: "# Posted")
        unbound.save(local)
        unbound.save(posted)
        let creates = PendingDocumentCreateStore(userDefaults: defaults)
        creates.save(
            PendingDocumentCreate(
                localID: local.documentID, title: "Doc", parentID: nil, createdAt: Date(), serverOrigin: otherServer,
                ownerUserID: owner))
        var checkpointed = PendingDocumentCreate(
            localID: UUID(), title: "Doc", parentID: nil, createdAt: Date(), serverOrigin: otherServer,
            ownerUserID: owner)
        checkpointed.syncedServerID = posted.documentID
        creates.save(checkpointed)

        onThisServer(defaults).assignServersToEarlierDrafts()

        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)
        XCTAssertEqual(there.draft(for: local.documentID)?.markdown, "# Local")
        XCTAssertEqual(there.draft(for: posted.documentID)?.markdown, "# Posted")
        XCTAssertNil(onThisServer(defaults).draft(for: local.documentID), "not the stored server's")
        XCTAssertNil(onThisServer(defaults).draft(for: posted.documentID))
    }

    /// An earlier build could leave a native draft under its bare id beside a classic one for the
    /// same account and page; placed on one server they share a slot, and the newer is kept.
    func testTwoEarlierDraftsPlacedInOneSlotKeepTheNewer() throws {
        let (_, defaults) = makeStore()
        let classicNewer = UUID()
        let nativeNewer = UUID()
        try writeEarlierBlob(
            [
                "\(owner.uuidString)|\(classicNewer.uuidString)": PendingDraft(
                    documentID: classicNewer, title: "Doc", markdown: "# Classic, newer",
                    updatedAt: Date(timeIntervalSince1970: 2_000), ownerUserID: owner),
                classicNewer.uuidString: nativeDraft(
                    id: classicNewer, server: server, markdown: "# Native, older",
                    updatedAt: Date(timeIntervalSince1970: 1_000)),
                "\(owner.uuidString)|\(nativeNewer.uuidString)": PendingDraft(
                    documentID: nativeNewer, title: "Doc", markdown: "# Classic, older",
                    updatedAt: Date(timeIntervalSince1970: 1_000), ownerUserID: owner),
                nativeNewer.uuidString: nativeDraft(
                    id: nativeNewer, server: server, markdown: "# Native, newer",
                    updatedAt: Date(timeIntervalSince1970: 2_000)),
            ], in: defaults)

        onThisServer(defaults).assignServersToEarlierDrafts()

        XCTAssertEqual(onThisServer(defaults).draft(for: classicNewer)?.markdown, "# Classic, newer")
        XCTAssertEqual(onThisServer(defaults).draft(for: nativeNewer)?.markdown, "# Native, newer")
        XCTAssertEqual(onThisServer(defaults).allDraftsOfEveryAccount().count, 2, "one draft per slot")
    }

    /// A native draft's replica names its server even when an older build dropped the stamp and
    /// the key's server suffix: it is read, replaced and removed on that server only.
    func testANativeDraftWithNoServerStampBelongsToItsReplicasServer() throws {
        let (_, defaults) = makeStore()
        let id = UUID()
        try writeEarlierBlob(
            ["\(owner.uuidString)|\(id.uuidString)": nativeDraft(id: id, server: server)], in: defaults)
        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)

        XCTAssertEqual(onThisServer(defaults).draft(for: id)?.markdown, "# Native")
        XCTAssertEqual(onThisServer(defaults).allDraftsOnThisServer().map(\.documentID), [id])
        XCTAssertNil(there.draft(for: id))
        there.remove(documentID: id)
        XCTAssertNotNil(onThisServer(defaults).draft(for: id), "another server's remove keeps it")

        onThisServer(defaults).save(nativeDraft(id: id, server: server, markdown: "# Typed", updatedAt: Date()))
        XCTAssertEqual(
            onThisServer(defaults).allDraftsOfEveryAccount().map(\.markdown), ["# Typed"], "replaced in its slot")
        onThisServer(defaults).remove(documentID: id)
        XCTAssertTrue(onThisServer(defaults).allDraftsOfEveryAccount().isEmpty)
    }

    private func ownedDraft(_ id: UUID, by account: UUID, markdown: String) -> PendingDraft {
        PendingDraft(documentID: id, title: "Doc", markdown: markdown, updatedAt: Date(), ownerUserID: account)
    }

    /// Another account's earlier draft may have been written on another server, so the stored
    /// server is no evidence for it: it waits, kept and shown nowhere, until that account's own
    /// sign-in files it there. Placing one account's drafts never touches another's.
    func testAnotherAccountsEarlierDraftWaitsForThatAccountsSignIn() throws {
        let (_, defaults) = makeStore()
        let mine = UUID()
        let theirs = UUID()
        try writeEarlierBlob(
            [
                "\(owner.uuidString)|\(mine.uuidString)": ownedDraft(mine, by: owner, markdown: "# Mine"),
                "\(otherAccount.uuidString)|\(theirs.uuidString)": ownedDraft(
                    theirs, by: otherAccount, markdown: "# Theirs"),
            ], in: defaults)
        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)

        onThisServer(defaults).assignServersToEarlierDrafts()
        XCTAssertEqual(onThisServer(defaults).draft(for: mine)?.markdown, "# Mine", "the signed-in account's")
        there.assignServerToDraftsOf(owner)

        signIn(otherAccount, in: defaults)
        XCTAssertNil(onThisServer(defaults).draft(for: theirs), "not filed on the stored server")
        XCTAssertNil(there.draft(for: theirs), "nor by another account's sign-in")
        XCTAssertEqual(there.allDraftsOfEveryAccount().count, 2, "kept")

        there.assignServerToDraftsOf(otherAccount)
        XCTAssertEqual(there.draft(for: theirs)?.markdown, "# Theirs")
        signIn(owner, in: defaults)
        XCTAssertEqual(onThisServer(defaults).draft(for: mine)?.markdown, "# Mine", "never moved")
    }

    /// With no session at all at the first launch, an owned draft may have been written on
    /// another server, which the stored one is no evidence against: it waits, kept and shown
    /// nowhere, until its account's next sign-in files it on that sign-in's server.
    func testWithNoSessionAnOwnedEarlierDraftWaitsForItsAccountsSignIn() throws {
        let (_, defaults) = makeStore()
        let theirs = UUID()
        try writeEarlierBlob(
            [
                "\(otherAccount.uuidString)|\(theirs.uuidString)": ownedDraft(
                    theirs, by: otherAccount, markdown: "# Theirs")
            ],
            in: defaults)
        signIn(nil, in: defaults)

        onThisServer(defaults).assignServersToEarlierDrafts()
        signIn(otherAccount, in: defaults)
        XCTAssertNil(onThisServer(defaults).draft(for: theirs), "not filed on the stored server")
        XCTAssertEqual(onThisServer(defaults).allDraftsOfEveryAccount().count, 1, "kept")

        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)
        there.assignServerToDraftsOf(otherAccount)
        XCTAssertEqual(there.draft(for: theirs)?.markdown, "# Theirs")
    }

    /// An earlier native draft names its server by its replica, even with no stamp and a key with
    /// no server: placed there, it never takes the slot of this server's draft of the same page.
    func testAnEarlierNativeDraftIsPlacedOnItsReplicasServer() throws {
        let (_, defaults) = makeStore()
        let id = UUID()
        try writeEarlierBlob(
            [
                "\(owner.uuidString)|\(id.uuidString)": nativeDraft(
                    id: id, server: otherServer, updatedAt: Date(timeIntervalSince1970: 1_000)),
                id.uuidString: PendingDraft(
                    documentID: id, title: "Doc", markdown: "# Classic", updatedAt: Date(timeIntervalSince1970: 2_000),
                    ownerUserID: owner),
            ], in: defaults)

        onThisServer(defaults).assignServersToEarlierDrafts()

        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)
        XCTAssertEqual(there.draft(for: id)?.markdown, "# Native")
        XCTAssertEqual(there.allDraftsOnThisServer().map(\.markdown), ["# Native"], "only there")
        XCTAssertEqual(onThisServer(defaults).draft(for: id)?.markdown, "# Classic", "and both kept")
    }

    /// A photo the draft names was queued against a server: that is where the draft was written.
    func testAnEarlierDraftGoesToTheServerAPhotoItNamesWasQueuedFor() throws {
        let (_, defaults) = makeStore()
        let photo = UUID()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        PendingAttachmentStore(userDefaults: defaults, directory: directory).save(
            PendingAttachment(
                localID: photo, documentID: UUID(), createdAt: Date(), serverOrigin: otherServer,
                ownerUserID: otherAccount))
        let theirs = UUID()
        let markdown = "# Trip\n\n![](\(pendingAttachmentPlaceholderURL(for: photo)))"
        try writeEarlierBlob(
            [
                "\(otherAccount.uuidString)|\(theirs.uuidString)": ownedDraft(
                    theirs, by: otherAccount, markdown: markdown)
            ],
            in: defaults)

        onThisServer(defaults).assignServersToEarlierDrafts()
        signIn(otherAccount, in: defaults)

        XCTAssertEqual(
            PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer).draft(for: theirs)?.markdown, markdown)
    }

    /// A blob repaired later is placed by the same evidence as the first launch's drafts, with the
    /// account signed in then: another account's waits, and a create names its draft's server.
    func testARepairedEarlierBlobPlacesDraftsByTheSameEvidence() throws {
        let (_, defaults) = makeStore()
        defaults.set(Data("damaged by an earlier build".utf8), forKey: "dev.llun.Schrift.pendingDrafts")
        onThisServer(defaults).assignServersToEarlierDrafts()
        let theirs = UUID()
        let created = UUID()
        PendingDocumentCreateStore(userDefaults: defaults).save(
            PendingDocumentCreate(
                localID: created, title: "Doc", parentID: nil, createdAt: Date(), serverOrigin: otherServer,
                ownerUserID: owner))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        defaults.set(
            try encoder.encode([
                "\(otherAccount.uuidString)|\(theirs.uuidString)": ownedDraft(
                    theirs, by: otherAccount, markdown: "# Theirs"),
                "\(owner.uuidString)|\(created.uuidString)": ownedDraft(created, by: owner, markdown: "# Created"),
            ]), forKey: "dev.llun.Schrift.pendingDrafts.unreadable")

        XCTAssertTrue(onThisServer(defaults).recoverQuarantinedDrafts())

        let there = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)
        XCTAssertEqual(there.draft(for: created)?.markdown, "# Created", "its create names the server")
        XCTAssertNil(onThisServer(defaults).draft(for: created))
        signIn(otherAccount, in: defaults)
        XCTAssertNil(onThisServer(defaults).draft(for: theirs), "another account's waits for its own sign-in")
        XCTAssertEqual(there.allDraftsOfEveryAccount().count, 2, "kept")
    }

    func testAnEarlierBlobRepairedLaterGoesToTheFirstLaunchServer() throws {
        let (_, defaults) = makeStore()
        let key = "dev.llun.Schrift.pendingDrafts"
        defaults.set(Data("damaged by an earlier build".utf8), forKey: key)
        PendingDraftStore(userDefaults: defaults, serverOrigin: server).assignServersToEarlierDrafts()
        // A decoder repair ships: the blob now reads as an owned draft with no server.
        let earlier = makeDraft(markdown: "# Earlier")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        defaults.set(
            try encoder.encode(["\(owner.uuidString)|\(earlier.documentID.uuidString)": earlier]),
            forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        let other = PendingDraftStore(userDefaults: defaults, serverOrigin: otherServer)

        XCTAssertTrue(other.recoverQuarantinedDrafts())

        XCTAssertNil(other.draft(for: earlier.documentID), "never the server of the store that repaired it")
        XCTAssertEqual(
            PendingDraftStore(userDefaults: defaults, serverOrigin: server).draft(for: earlier.documentID)?.markdown,
            "# Earlier")
    }

    private func quarantine(_ drafts: [String: PendingDraft], in defaults: UserDefaults) throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        defaults.set(try encoder.encode(drafts), forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
    }

    /// A repaired blob places owned drafts by the account recorded at the first launch only —
    /// never by whoever is signed in at the repair; another account's waits for its own server.
    func testARepairedBlobPlacesOnlyTheRecordedSignedInAccountsDrafts() throws {
        let (_, defaults) = makeStore()
        defaults.set(Data("damaged by an earlier build".utf8), forKey: "dev.llun.Schrift.pendingDrafts")
        signIn(owner, in: defaults)
        onThisServer(defaults).assignServersToEarlierDrafts()
        let mine = UUID()
        let theirs = UUID()
        try quarantine(
            [
                "\(owner.uuidString)|\(mine.uuidString)": ownedDraft(mine, by: owner, markdown: "# Mine"),
                "\(otherAccount.uuidString)|\(theirs.uuidString)": ownedDraft(
                    theirs, by: otherAccount, markdown: "# Theirs"),
            ], in: defaults)

        // Signed out at the repair, so nothing but the record can place the drafts.
        signIn(nil, in: defaults)
        XCTAssertTrue(onThisServer(defaults).recoverQuarantinedDrafts())

        signIn(owner, in: defaults)
        XCTAssertEqual(onThisServer(defaults).draft(for: mine)?.markdown, "# Mine")
        XCTAssertNil(onThisServer(defaults).draft(for: theirs, owner: otherAccount), "another account's waits")
        XCTAssertEqual(onThisServer(defaults).allDraftsOfEveryAccount().count, 2, "kept")
    }

    /// A repair while an account is signed in files that account's recovered drafts left waiting
    /// on this server, as its sign-in would; another account's still wait for their own.
    func testARepairWhileSignedInFilesThatAccountsWaitingDrafts() throws {
        let (_, defaults) = makeStore()
        defaults.set(Data("damaged by an earlier build".utf8), forKey: "dev.llun.Schrift.pendingDrafts")
        signIn(nil, in: defaults)
        onThisServer(defaults).assignServersToEarlierDrafts()
        let mine = UUID()
        let theirs = UUID()
        try quarantine(
            [
                "\(owner.uuidString)|\(mine.uuidString)": ownedDraft(mine, by: owner, markdown: "# Mine"),
                "\(otherAccount.uuidString)|\(theirs.uuidString)": ownedDraft(
                    theirs, by: otherAccount, markdown: "# Theirs"),
            ], in: defaults)
        signIn(owner, in: defaults)

        XCTAssertTrue(onThisServer(defaults).recoverQuarantinedDrafts())

        XCTAssertEqual(onThisServer(defaults).draft(for: mine)?.markdown, "# Mine")
        XCTAssertNil(onThisServer(defaults).draft(for: theirs, owner: otherAccount), "another account's waits")
        XCTAssertEqual(onThisServer(defaults).allDraftsOfEveryAccount().count, 2, "kept")
    }

    // MARK: - Drafts set aside while no account was known

    /// A bare-key draft is only ever read now: an owner-less save must not replace it, or the
    /// set-aside copy would be lost to a draft no account can replay.
    func testAnOwnerlessSaveNeverReplacesASetAsideBareKeyDraft() throws {
        let (store, defaults) = makeStore()
        let documentID = UUID()
        let setAside = PendingDraft(
            documentID: documentID, title: "Doc", markdown: "# Set aside",
            updatedAt: Date(timeIntervalSince1970: 1_000))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        defaults.set(
            try encoder.encode([documentID.uuidString: setAside]), forKey: "dev.llun.Schrift.pendingDrafts")
        signIn(nil, in: defaults)

        store.save(
            PendingDraft(
                documentID: documentID, title: "Doc", markdown: "# Newer",
                updatedAt: Date(timeIntervalSince1970: 2_000)))

        XCTAssertEqual(store.allDraftsOfEveryAccount().map(\.markdown), ["# Set aside"])
    }

    /// A slot an earlier build of this change wrote while the account was unknown is read like
    /// any set-aside draft: shown to nobody, replayed by nobody, never deleted.
    func testAnUnknownAccountSlotStaysSetAsideForEveryAccount() throws {
        let (store, defaults) = makeStore()
        let documentID = UUID()
        let slot = PendingDraft(documentID: documentID, title: "Doc", markdown: "# Meanwhile", updatedAt: Date())
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        defaults.set(
            try encoder.encode(["unknown-3|\(documentID.uuidString)": slot]), forKey: "dev.llun.Schrift.pendingDrafts")

        XCTAssertNil(store.draft(for: documentID))
        store.save(PendingDraft(documentID: documentID, title: "Doc", markdown: "# Mine", updatedAt: Date()))
        store.remove(documentID: documentID)
        signIn(otherAccount, in: defaults)
        XCTAssertNil(store.draft(for: documentID))

        XCTAssertEqual(store.allDraftsOfEveryAccount().map(\.markdown), ["# Meanwhile"], "kept")
    }

    // MARK: - Unreadable drafts from before account scoping

    func testAnEarlierBlobRepairedLaterGoesToTheFirstLaunchAccountNotTheCurrentOne() throws {
        let (store, defaults) = makeStore()
        let key = "dev.llun.Schrift.pendingDrafts"
        defaults.set(Data("damaged by an earlier build".utf8), forKey: key)
        store.assignOwnersToEarlierDrafts()
        signIn(otherAccount, in: defaults)
        // A decoder repair ships: the blob now reads as an earlier-build draft with no owner.
        let earlier = UUID()
        try storeLegacyDraft(earlier, markdown: "# Earlier", in: defaults)
        let repaired = try XCTUnwrap(defaults.data(forKey: key))
        defaults.set(repaired, forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        defaults.removeObject(forKey: key)

        XCTAssertTrue(store.recoverQuarantinedDrafts())

        XCTAssertNil(store.draft(for: earlier), "never the account signed in at the repair")
        signIn(owner, in: defaults)
        XCTAssertEqual(store.draft(for: earlier)?.markdown, "# Earlier")
    }

    func testAnEarlierBlobWithNoFirstLaunchAccountStaysSetAside() throws {
        let (store, defaults) = makeStore()
        signIn(nil, in: defaults)
        defaults.set(Data("damaged".utf8), forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        store.assignOwnersToEarlierDrafts()
        signIn(owner, in: defaults)
        let earlier = UUID()
        try storeLegacyDraft(earlier, markdown: "# Earlier", in: defaults)
        let repaired = try XCTUnwrap(defaults.data(forKey: "dev.llun.Schrift.pendingDrafts"))
        defaults.set(repaired, forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        defaults.removeObject(forKey: "dev.llun.Schrift.pendingDrafts")

        XCTAssertTrue(store.recoverQuarantinedDrafts())

        XCTAssertNil(store.draft(for: earlier))
        XCTAssertEqual(store.allDraftsOfEveryAccount().map(\.markdown), ["# Earlier"], "kept")
    }

    func testRecoveryKeepsOneDraftPerAccountAndDocument() throws {
        let (store, defaults) = makeStore()
        let recovered = makeDraft(markdown: "older", updatedAt: Date(timeIntervalSince1970: 1_000))
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        // Recovered under a bare key, while the live copy sits under `<owner>|<document>`.
        defaults.set(
            try encoder.encode([recovered.documentID.uuidString: recovered]),
            forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        store.save(makeDraft(markdown: "newer", updatedAt: Date(timeIntervalSince1970: 2_000)))

        XCTAssertTrue(store.recoverQuarantinedDrafts())

        XCTAssertEqual(store.allDraftsOfEveryAccount().map(\.markdown), ["newer"])
    }

    /// A live blob equal to one already quarantined is one blob, not two: counting it twice would
    /// give the first-launch account a blob quarantined later.
    func testTheFirstLaunchCountsALiveDuplicateOfAQuarantinedBlobOnce() throws {
        let (store, defaults) = makeStore()
        let damaged = Data("damaged by an earlier build".utf8)
        defaults.set(damaged, forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        defaults.set(damaged, forKey: "dev.llun.Schrift.pendingDrafts")
        store.assignOwnersToEarlierDrafts()
        signIn(otherAccount, in: defaults)
        // After a decoder repair: the earlier blob reads, and a later one (an older build's,
        // written after the first launch) sits behind it.
        let earlier = UUID()
        let later = UUID()
        try storeLegacyDraft(earlier, markdown: "# Earlier", in: defaults)
        let first = try XCTUnwrap(defaults.data(forKey: "dev.llun.Schrift.pendingDrafts"))
        defaults.removeObject(forKey: "dev.llun.Schrift.pendingDrafts")
        try storeLegacyDraft(later, markdown: "# Later", in: defaults)
        let second = try XCTUnwrap(defaults.data(forKey: "dev.llun.Schrift.pendingDrafts"))
        defaults.removeObject(forKey: "dev.llun.Schrift.pendingDrafts")
        defaults.set(first, forKey: "dev.llun.Schrift.pendingDrafts.unreadable")
        defaults.set([second], forKey: "dev.llun.Schrift.pendingDrafts.unreadable.additional")

        XCTAssertTrue(store.recoverQuarantinedDrafts())

        signIn(owner, in: defaults)
        XCTAssertEqual(store.draft(for: earlier)?.markdown, "# Earlier")
        XCTAssertNil(store.draft(for: later), "the later blob is nobody's")
    }

    func testHasPendingTitleEditRoundTripsTrueFalseAndNil() {
        let (store, _) = makeStore()
        for value in [true, false, nil] as [Bool?] {
            let id = UUID()
            let draft = PendingDraft(
                documentID: id, title: "Doc", markdown: "Body", updatedAt: Date(timeIntervalSince1970: 1_000),
                ownerUserID: owner, hasPendingTitleEdit: value)
            store.save(draft)
            XCTAssertEqual(store.draft(for: id)?.hasPendingTitleEdit, value)
        }
    }

    func testLegacyReplicaDraftWithoutHasPendingTitleEditDecodesAsNil() {
        let suiteName = "PendingDraftStoreTests.LegacyReplica.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        SignedInUserStore(userDefaults: defaults).remember(owner)
        let origin = "https://docs.example.org"
        let store = PendingDraftStore(userDefaults: defaults, serverOrigin: origin)
        let documentID = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let generation = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
        let key = "\(owner.uuidString)|\(documentID.uuidString)|\(origin)"
        let legacyJSON = """
            {"\(key)":{"documentID":"\(documentID.uuidString)","title":"Unsent Rename","markdown":"Body",\
            "updatedAt":1000000,"ownerUserID":"\(owner.uuidString)","serverOrigin":"\(origin)",\
            "replica":{"scope":{"serverOrigin":"\(origin)","ownerUserID":"\(owner.uuidString)",\
            "org":"docs","documentID":"\(documentID.uuidString)"},"formatVersion":1,\
            "generation":"\(generation.uuidString)","revision":1,"projectionDigest":"abc"}}}
            """
        defaults.set(Data(legacyJSON.utf8), forKey: "dev.llun.Schrift.pendingDrafts")

        let loaded = store.draft(for: documentID)

        XCTAssertFalse(store.holdsUnreadableData, "missing hasPendingTitleEdit must decode cleanly")
        XCTAssertEqual(loaded?.title, "Unsent Rename")
        XCTAssertNotNil(loaded?.replica)
        XCTAssertNil(loaded?.hasPendingTitleEdit, "legacy draft decodes nil so replay keeps sending its title")
    }
}
