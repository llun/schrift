import XCTest

@testable import Schrift
@testable import SchriftCore

final class FavoriteOverlayTests: XCTestCase {
    private func document(_ id: UUID, isFavorite: Bool = false) -> Document {
        Document(
            id: id, title: "Doc", excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: isFavorite, depth: 1,
            numchild: 0, path: "0001", createdAt: Date(), updatedAt: Date(), userRole: nil,
            creator: nil)
    }

    private let a = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let b = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

    func testNoOverridesIsTheIdentity() {
        let pinned = [document(a, isFavorite: true)]
        let recent = [document(b)]
        let overlay = applyFavoriteOverrides(pinned: pinned, recent: recent, overrides: [:])
        XCTAssertEqual(overlay.pinned, pinned)
        XCTAssertEqual(overlay.recent, recent)
        XCTAssertTrue(overlay.confirmed.isEmpty)
    }

    /// A just-pinned document is simply **absent** from a `favorite_list/` issued before the
    /// POST, so flipping flags alone would leave the Pinned section without it.
    func testAPinIsInsertedIntoAPinnedListThatPredatesIt() {
        let overlay = applyFavoriteOverrides(
            pinned: [], recent: [document(a)], overrides: [a: true])
        XCTAssertEqual(overlay.pinned.map(\.id), [a])
        XCTAssertTrue(overlay.pinned[0].isFavorite)
        XCTAssertTrue(overlay.recent[0].isFavorite, "and the flag reaches the recents row too")
        XCTAssertTrue(overlay.confirmed.isEmpty, "the server has not caught up yet")
    }

    func testAnUnpinIsRemovedFromAPinnedListThatPredatesIt() {
        let overlay = applyFavoriteOverrides(
            pinned: [document(a, isFavorite: true)], recent: [document(a, isFavorite: true)],
            overrides: [a: false])
        XCTAssertTrue(overlay.pinned.isEmpty)
        XCTAssertFalse(overlay.recent[0].isFavorite)
    }

    /// **The property that makes this different from `deletedSinceLoad`.** Once the fetch
    /// agrees, the override has done its job and must be retired — kept, it would veto every
    /// later change made from another client for the life of the process.
    func testAnOverrideTheFetchAlreadyAgreesWithIsReportedAsConfirmed() {
        let overlay = applyFavoriteOverrides(
            pinned: [document(a, isFavorite: true)], recent: [document(a, isFavorite: true)],
            overrides: [a: true])
        XCTAssertEqual(overlay.confirmed, [a])
        XCTAssertEqual(overlay.pinned.map(\.id), [a], "and nothing is duplicated")
    }

    func testAnUnpinTheFetchAlreadyAgreesWithIsAlsoConfirmed() {
        let overlay = applyFavoriteOverrides(
            pinned: [], recent: [document(a)], overrides: [a: false])
        XCTAssertEqual(overlay.confirmed, [a])
    }

    /// Nothing to insert from: the document is in neither list. The next fetch brings it.
    func testAPinForADocumentAbsentFromBothListsInsertsNothing() {
        let overlay = applyFavoriteOverrides(pinned: [], recent: [], overrides: [a: true])
        XCTAssertTrue(overlay.pinned.isEmpty)
        XCTAssertTrue(overlay.confirmed.isEmpty)
    }

    func testSeveralOverridesAreAllApplied() {
        let overlay = applyFavoriteOverrides(
            pinned: [document(b, isFavorite: true)],
            recent: [document(a), document(b, isFavorite: true)],
            overrides: [a: true, b: false])
        XCTAssertEqual(overlay.pinned.map(\.id), [a])
        XCTAssertTrue(overlay.recent.first(where: { $0.id == a })!.isFavorite)
        XCTAssertFalse(overlay.recent.first(where: { $0.id == b })!.isFavorite)
    }

    func testApplyingTheFlagLeavesOtherRowsAlone() {
        let rows = [document(a), document(b)]
        let updated = applyingFavoriteFlag(rows, documentID: a, isFavorite: true)
        XCTAssertTrue(updated[0].isFavorite)
        XCTAssertFalse(updated[1].isFavorite)
    }

    // MARK: - recentsExcludingPinned

    /// The recents feed is fetched unfiltered (`isFavorite: nil`), so a pinned document is in
    /// both responses and used to render in both sections.
    func testADocumentInBothListsIsDroppedFromRecents() {
        let recents = recentsExcludingPinned(
            recent: [document(a, isFavorite: true), document(b)],
            pinned: [document(a, isFavorite: true)])
        XCTAssertEqual(recents.map(\.id), [b])
    }

    func testRecentsAreUntouchedWhenNothingIsPinned() {
        let recent = [document(a), document(b)]
        XCTAssertEqual(recentsExcludingPinned(recent: recent, pinned: []), recent)
    }

    /// Order and identity are preserved — this only ever removes.
    func testTheSurvivingRowsKeepTheirOrderAndContents() {
        let c = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let recent = [document(a), document(b, isFavorite: true), document(c)]
        let recents = recentsExcludingPinned(recent: recent, pinned: [document(b, isFavorite: true)])
        XCTAssertEqual(recents, [recent[0], recent[2]])
    }

    /// **Membership, never the flag.** The two can disagree because Pinned and Recent are fetched
    /// separately (a pin can land between them, or Pinned can hit its page cap): a favorite absent
    /// from `pinnedDocuments` may still be flagged `true` in the recents feed. Filtering on the
    /// flag would hide such a document from *both* sections; filtering on what the Pinned
    /// section actually renders can only ever move a row, never make it disappear from the
    /// screen. (Not, as an earlier draft said, because a cold start can leave the pinned cache
    /// empty while recents carries flagged rows — that shape is unreachable; see
    /// `recentsExcludingPinned`.)
    func testAFavoriteRowSurvivesWhenThePinnedListIsEmpty() {
        let recents = recentsExcludingPinned(recent: [document(a, isFavorite: true)], pinned: [])
        XCTAssertEqual(recents.map(\.id), [a])
    }

    func testEveryRecentBeingPinnedLeavesAnEmptyList() {
        let recents = recentsExcludingPinned(
            recent: [document(a, isFavorite: true)], pinned: [document(a, isFavorite: true)])
        XCTAssertTrue(recents.isEmpty)
    }

    /// A pinned document the recents feed does not carry is simply not there to remove.
    func testAPinnedDocumentAbsentFromRecentsRemovesNothing() {
        let recent = [document(a)]
        XCTAssertEqual(
            recentsExcludingPinned(recent: recent, pinned: [document(b, isFavorite: true)]), recent)
    }

    // MARK: - stablePinnedOrder

    private func pinned(_ id: UUID, updatedAt: TimeInterval, subtreeUpdatedAt: TimeInterval? = nil) -> Document {
        Document(
            id: id, title: "Doc", excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: true, depth: 1,
            numchild: 0, path: "0001", createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: updatedAt),
            subtreeUpdatedAt: subtreeUpdatedAt.map { Date(timeIntervalSince1970: $0) },
            userRole: nil, creator: nil)
    }

    /// The server's favorites order is unspecified, so the same set arriving in two orders must
    /// settle on one — otherwise the Pinned section reshuffles when a revalidation lands.
    func testPinnedOrderIsIndependentOfTheOrderTheServerReturned() {
        let docs = [pinned(a, updatedAt: 100), pinned(b, updatedAt: 200)]
        XCTAssertEqual(stablePinnedOrder(docs).map(\.id), [b, a], "most recently edited first")
        XCTAssertEqual(stablePinnedOrder(docs.reversed()).map(\.id), stablePinnedOrder(docs).map(\.id))
    }

    func testPinnedOrderBreaksTimestampTiesByID() {
        let docs = [pinned(b, updatedAt: 100), pinned(a, updatedAt: 100)]
        XCTAssertEqual(stablePinnedOrder(docs).map(\.id), [a, b])
        XCTAssertEqual(stablePinnedOrder(docs.reversed()).map(\.id), [a, b])
    }

    /// On Docs 6.2.0 a pinned project moves up when one of its subpages changes
    /// (`subtreeUpdatedAt`); on Docs 6.1.1 (`subtreeUpdatedAt == nil`) order stays on `updatedAt`.
    func testPinnedOrderUsesSubtreeUpdatedAtWhenPresentAndFallsBackToUpdatedAt() {
        let projectWithRecentSubpage = pinned(a, updatedAt: 100, subtreeUpdatedAt: 300)
        let newerStandalonePage = pinned(b, updatedAt: 200, subtreeUpdatedAt: nil)
        XCTAssertEqual(stablePinnedOrder([newerStandalonePage, projectWithRecentSubpage]).map(\.id), [a, b])

        let docs61A = pinned(a, updatedAt: 100, subtreeUpdatedAt: nil)
        let docs61B = pinned(b, updatedAt: 200, subtreeUpdatedAt: nil)
        XCTAssertEqual(stablePinnedOrder([docs61A, docs61B]).map(\.id), [b, a])
    }

    func testDocumentRowDateShowsSubtreeUpdatedAtWhenPresentAndUpdatedAtWhenAbsent() {
        let en = Locale(identifier: "en_US")
        let now = Date(timeIntervalSince1970: 10_000)
        let withSubtree = pinned(a, updatedAt: 1_000, subtreeUpdatedAt: 9_940)  // 1 min ago vs ~2.5 hr ago
        let withoutSubtree = pinned(b, updatedAt: 1_000, subtreeUpdatedAt: nil)
        let atSubtreeDate = pinned(a, updatedAt: 9_940, subtreeUpdatedAt: nil)

        XCTAssertEqual(
            documentRowDate(withSubtree, locale: en, relativeTo: now),
            documentRowDate(atSubtreeDate, locale: en, relativeTo: now))
        XCTAssertNotEqual(
            documentRowDate(withSubtree, locale: en, relativeTo: now),
            documentRowDate(withoutSubtree, locale: en, relativeTo: now))
    }
}
