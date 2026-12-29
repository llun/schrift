import XCTest

@testable import SchriftCore

final class WatchSnapshotTests: XCTestCase {
    private let owner = UUID(uuidString: "AAAAAAAA-AAAA-4AAA-8AAA-AAAAAAAAAAAA")!
    private let now = Date(timeIntervalSince1970: 1_000_000)

    private func makeDocument(
        id: UUID, title: String? = "Doc", updatedAt: Date = Date(timeIntervalSince1970: 900),
        subtreeUpdatedAt: Date? = nil, canEdit: Bool = false
    ) -> Document {
        var abilities = DocumentAbilities()
        abilities.update = canEdit
        return Document(
            id: id, title: title, excerpt: nil, abilities: abilities,
            linkReach: .restricted, linkRole: .reader, computedLinkReach: nil, computedLinkRole: nil,
            isFavorite: false, depth: 1, numchild: 0, path: "0001",
            createdAt: Date(timeIntervalSince1970: 0), updatedAt: updatedAt,
            subtreeUpdatedAt: subtreeUpdatedAt, userRole: .owner, creator: nil)
    }

    private func id(_ n: Int) -> UUID {
        UUID(uuidString: String(format: "%08d-0000-4000-8000-000000000000", n))!
    }

    private func cached(_ documentID: UUID, markdown: String) -> CachedDocumentContent {
        CachedDocumentContent(
            documentID: documentID, title: "Cached", markdown: markdown, syncedAt: now)
    }

    // MARK: - Builder

    func testBuilderCarriesTitleAndServerUpdateTime() {
        let document = makeDocument(id: id(1), title: "Plans", updatedAt: Date(timeIntervalSince1970: 500))

        let built = makeWatchSnapshot(
            pinned: [document], recent: [], content: { _ in nil }, hasReplica: { _ in false }, ownerUserID: owner,
            now: now)

        XCTAssertEqual(built.pinned.first?.title, "Plans")
        XCTAssertEqual(built.pinned.first?.updatedAt, Date(timeIntervalSince1970: 500))
        XCTAssertEqual(built.syncedAt, now)
    }

    func testBuilderSendsTheMarkdownTheCallerMakesOfTheCachedBody() {
        let built = makeWatchSnapshot(
            pinned: [makeDocument(id: id(1))], recent: [],
            content: { CachedDocumentContent(documentID: $0, title: nil, markdown: "body", syncedAt: now) },
            markdown: { $0.markdown + " and formula" }, hasReplica: { _ in false }, ownerUserID: owner, now: now)

        XCTAssertEqual(built.pinned.first?.markdown, "body and formula")
    }

    func testBuilderShowsTheDateOfTheLatestChangeInAnySubpage() {
        let document = makeDocument(id: id(1), subtreeUpdatedAt: Date(timeIntervalSince1970: 950))

        let built = makeWatchSnapshot(
            pinned: [document], recent: [], content: { _ in nil }, hasReplica: { _ in false }, ownerUserID: owner,
            now: now)

        XCTAssertEqual(built.pinned.first?.updatedAt, Date(timeIntervalSince1970: 950))
    }

    func testBuilderKeepsPinnedOrderAndRemovesPinnedFromRecent() {
        let pinned = [makeDocument(id: id(1)), makeDocument(id: id(2))]
        let recent = [makeDocument(id: id(3)), makeDocument(id: id(1)), makeDocument(id: id(4))]

        let snapshot = makeWatchSnapshot(
            pinned: pinned, recent: recent, content: { _ in nil }, hasReplica: { _ in false }, ownerUserID: owner,
            now: now)

        XCTAssertEqual(snapshot.pinned.map(\.id), [id(1), id(2)])
        XCTAssertEqual(snapshot.recent.map(\.id), [id(3), id(4)])
        XCTAssertEqual(snapshot.ownerUserID, owner)
        XCTAssertEqual(snapshot.syncedAt, now)
    }

    func testBuilderCapsRecentAtTwenty() {
        let recent = (1...25).map { makeDocument(id: id($0)) }

        let snapshot = makeWatchSnapshot(
            pinned: [], recent: recent, content: { _ in nil }, hasReplica: { _ in false }, ownerUserID: owner, now: now)

        XCTAssertEqual(snapshot.recent.count, 20)
        XCTAssertEqual(snapshot.recent.map(\.id), (1...20).map(id))
    }

    func testBuilderTakesMarkdownOnlyWhenCached() {
        let cachedID = id(1)
        let uncachedID = id(2)

        let snapshot = makeWatchSnapshot(
            pinned: [], recent: [makeDocument(id: cachedID), makeDocument(id: uncachedID)],
            content: { $0 == cachedID ? self.cached(cachedID, markdown: "# Hello") : nil },
            hasReplica: { _ in false }, ownerUserID: owner, now: now)

        XCTAssertEqual(snapshot.recent.first?.markdown, "# Hello")
        XCTAssertNil(snapshot.recent.last?.markdown)
    }

    func testBuilderReadsCanEditFromAbilities() {
        let snapshot = makeWatchSnapshot(
            pinned: [], recent: [makeDocument(id: id(1), canEdit: true), makeDocument(id: id(2))],
            content: { _ in nil }, hasReplica: { _ in false }, ownerUserID: owner, now: now)

        XCTAssertEqual(snapshot.recent.map(\.canEdit), [true, false])
    }

    func testBuilderTicksOnlyWhenEditableAndReplicated() {
        let replicated = id(1)
        let snapshot = makeWatchSnapshot(
            pinned: [],
            recent: [
                makeDocument(id: replicated, canEdit: true), makeDocument(id: id(2), canEdit: true),
                makeDocument(id: id(3)),
            ],
            content: { _ in nil }, hasReplica: { $0 == replicated }, ownerUserID: owner, now: now)

        XCTAssertEqual(snapshot.recent.map(\.canTick), [true, false, false])
    }

    // MARK: - Acceptance rule

    private func snapshot(owner: UUID?, at seconds: TimeInterval) -> WatchSnapshot {
        WatchSnapshot(ownerUserID: owner, syncedAt: Date(timeIntervalSince1970: seconds), pinned: [], recent: [])
    }

    func testAcceptanceIgnoresOlderSnapshot() {
        let current = snapshot(owner: owner, at: 200)
        let incoming = snapshot(owner: owner, at: 100)

        XCTAssertEqual(watchSnapshotToKeep(current: current, incoming: incoming), current)
    }

    func testAcceptanceKeepsNewerSnapshot() {
        let current = snapshot(owner: owner, at: 100)
        let incoming = snapshot(owner: owner, at: 200)

        XCTAssertEqual(watchSnapshotToKeep(current: current, incoming: incoming), incoming)
    }

    func testAcceptanceReplacesForAnotherOwnerWhenLater() {
        let current = snapshot(owner: owner, at: 100)
        let incoming = snapshot(owner: id(9), at: 200)

        XCTAssertEqual(watchSnapshotToKeep(current: current, incoming: incoming), incoming)
    }

    func testAcceptanceIgnoresStaleSnapshotOfAnotherOwner() {
        let current = snapshot(owner: owner, at: 200)
        let incoming = snapshot(owner: id(9), at: 100)

        XCTAssertEqual(watchSnapshotToKeep(current: current, incoming: incoming), current)
    }

    func testAcceptanceKeepsClearAgainstStaleSnapshotArrivingLate() {
        let cleared = WatchSnapshot.cleared(at: Date(timeIntervalSince1970: 200))
        let stale = snapshot(owner: owner, at: 100)

        XCTAssertEqual(watchSnapshotToKeep(current: cleared, incoming: stale), cleared)
    }

    func testAcceptanceTakesSnapshotAfterClear() {
        let cleared = WatchSnapshot.cleared(at: Date(timeIntervalSince1970: 100))
        let next = snapshot(owner: id(9), at: 200)

        XCTAssertEqual(watchSnapshotToKeep(current: cleared, incoming: next), next)
    }

    func testSameContentIgnoresSyncedAt() {
        XCTAssertTrue(snapshot(owner: owner, at: 100).hasSameContent(as: snapshot(owner: owner, at: 200)))
        XCTAssertFalse(snapshot(owner: owner, at: 100).hasSameContent(as: snapshot(owner: id(9), at: 100)))
        XCTAssertFalse(
            snapshot(owner: owner, at: 100).hasSameContent(
                as: WatchSnapshot.cleared(at: Date(timeIntervalSince1970: 100))))
    }

    func testAcceptanceReplacesWithClearedSnapshot() {
        let current = snapshot(owner: owner, at: 200)
        let cleared = WatchSnapshot.cleared(at: Date(timeIntervalSince1970: 100))

        XCTAssertEqual(watchSnapshotToKeep(current: current, incoming: cleared), cleared)
    }

    func testAcceptanceIgnoresUnknownFormatVersion() {
        let current = snapshot(owner: owner, at: 100)
        let incoming = WatchSnapshot(
            formatVersion: 99, ownerUserID: owner, syncedAt: Date(timeIntervalSince1970: 200), pinned: [],
            recent: [])

        XCTAssertNil(watchSnapshotToKeep(current: current, incoming: incoming))
    }

    // MARK: - Codec

    func testCodecRoundTrips() throws {
        let document = WatchDocument(
            id: id(1), title: "Title", updatedAt: Date(timeIntervalSince1970: 900.5), canEdit: true,
            canTick: true, markdown: "# Body")
        let original = WatchSnapshot(
            ownerUserID: owner, syncedAt: Date(timeIntervalSince1970: 1_000_000.123), pinned: [document],
            recent: [])

        let decoded = try WatchSnapshotCodec.decode(WatchSnapshotCodec.encode(original))

        XCTAssertEqual(decoded, original)
    }

    func testEncodedSnapshotCarriesOnlyDocumentFields() throws {
        let document = WatchDocument(
            id: id(1), title: "Title", updatedAt: now, canEdit: true, canTick: true, markdown: "# Body")
        let snapshot = WatchSnapshot(
            ownerUserID: owner, syncedAt: now, pinned: [document], recent: [])

        let data = try WatchSnapshotCodec.encode(snapshot)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        // No cookie, token or other credential can ride along: the key set is exact.
        XCTAssertEqual(Set(object.keys), ["formatVersion", "ownerUserID", "syncedAt", "pinned", "recent"])
        let pinned = try XCTUnwrap(object["pinned"] as? [[String: Any]])
        let encodedDocument = try XCTUnwrap(pinned.first)
        XCTAssertEqual(
            Set(encodedDocument.keys), ["id", "title", "updatedAt", "canEdit", "canTick", "markdown"])
    }
}
