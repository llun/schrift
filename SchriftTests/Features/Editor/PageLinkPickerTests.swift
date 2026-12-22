import XCTest

@testable import Schrift
@testable import SchriftCore

/// The `[[` page picker's pure pieces: ranking and the picker's key/state helpers.
final class PageLinkPickerTests: XCTestCase {
    private let currentID = UUID(uuidString: "8B1B1B1B-1B1B-4B1B-8B1B-1B1B1B1B1B1B")!

    private func document(
        _ title: String?, id: UUID = UUID(), updatedAt: TimeInterval = 0
    ) -> Document {
        Document(
            id: id, title: title, excerpt: nil, abilities: DocumentAbilities(), linkReach: .restricted,
            linkRole: .reader, isFavorite: false, depth: 1, numchild: 0, path: "0001",
            createdAt: Date(timeIntervalSince1970: 0), updatedAt: Date(timeIntervalSince1970: updatedAt),
            userRole: .owner, creator: nil)
    }

    // MARK: - Ranking

    func testTitlePrefixRanksAboveWordPrefixAboveContains() {
        let contains = document("Prerelease plan", updatedAt: 300)
        let wordPrefix = document("Schrift release checklist", updatedAt: 200)
        let prefix = document("Release notes 1.4", updatedAt: 100)
        let ranked = rankedPageLinkCandidates(
            query: "rel", documents: [contains, wordPrefix, prefix], excluding: currentID)
        XCTAssertEqual(ranked.map(\.id), [prefix.id, wordPrefix.id, contains.id])
    }

    func testMatchingIgnoresCaseAndDiacritics() {
        let resume = document("Résumé draft")
        XCTAssertEqual(
            rankedPageLinkCandidates(query: "RESUME", documents: [resume], excluding: currentID).map(\.id),
            [resume.id])
        XCTAssertEqual(
            rankedPageLinkCandidates(query: "résumé", documents: [document("resume")], excluding: currentID).count,
            1)
    }

    func testNonMatchingTitlesAreDropped() {
        XCTAssertTrue(
            rankedPageLinkCandidates(query: "zzz", documents: [document("Release notes")], excluding: currentID)
                .isEmpty)
    }

    func testEveryWordOfTheQueryMustAppear() {
        let plan = document("Project plan 2026")
        let other = document("Project notes")
        XCTAssertEqual(
            rankedPageLinkCandidates(query: "proj 2026", documents: [plan, other], excluding: currentID).map(\.id),
            [plan.id])
    }

    func testAnEmptyQueryOffersTheMostRecentlyUpdatedFirst() {
        let old = document("Old", updatedAt: 1)
        let new = document("New", updatedAt: 3)
        let middle = document("Middle", updatedAt: 2)
        XCTAssertEqual(
            rankedPageLinkCandidates(query: "", documents: [old, new, middle], excluding: currentID).map(\.id),
            [new.id, middle.id, old.id])
    }

    func testTheCurrentDocumentAndRepeatsAreExcluded() {
        let current = document("Release notes", id: currentID)
        let untitled = document(nil)
        let blank = document("   ")
        let shared = document("Release plan")
        let ranked = rankedPageLinkCandidates(
            query: "", documents: [current, untitled, blank, shared, shared], excluding: currentID)
        // Untitled pages are offered for an empty query (see below); the current page and repeats never.
        XCTAssertEqual(Set(ranked.map(\.id)), [untitled.id, blank.id, shared.id])
        XCTAssertEqual(ranked.count, 3)
    }

    func testTheFirstCopyOfARepeatedDocumentWins() {
        let id = UUID()
        let fresh = document("Renamed", id: id)
        let stale = document("Old name", id: id)
        XCTAssertEqual(
            rankedPageLinkCandidates(query: "", documents: [fresh, stale], excluding: currentID).map(\.title),
            ["Renamed"])
    }

    func testResultsAreCappedAtTheLimit() {
        let documents = (0..<10).map { document("Page \($0)", updatedAt: TimeInterval($0)) }
        XCTAssertEqual(rankedPageLinkCandidates(query: "page", documents: documents, excluding: currentID).count, 6)
        XCTAssertEqual(
            rankedPageLinkCandidates(query: "page", documents: documents, excluding: currentID, limit: 2).count, 2)
    }

    func testTheMatchRangeIsTheFirstFoldedOccurrence() throws {
        let title = "Schrift Release"
        let range = try XCTUnwrap(pageLinkMatchRange(in: title, query: "rel"))
        XCTAssertEqual(String(title[range]), "Rel")
        XCTAssertNil(pageLinkMatchRange(in: title, query: ""))
        XCTAssertNil(pageLinkMatchRange(in: title, query: "zzz"))
    }

    // MARK: - Keys and dismissal

    func testArrowKeysWrapAroundTheRows() {
        XCTAssertEqual(movedPageLinkHighlight(0, by: .down, count: 3), 1)
        XCTAssertEqual(movedPageLinkHighlight(2, by: .down, count: 3), 0)
        XCTAssertEqual(movedPageLinkHighlight(0, by: .up, count: 3), 2)
        XCTAssertEqual(movedPageLinkHighlight(1, by: .escape, count: 3), 1)
        XCTAssertEqual(movedPageLinkHighlight(5, by: .down, count: 0), 0)
    }

    /// The empty "No matching pages" state has no row to move to, so the arrows keep moving
    /// the caret; Escape still closes the card.
    func testArrowsAreClaimedOnlyWithRowsAndEscapeAlways() {
        XCTAssertTrue(pageLinkPickerClaims(.up, matchCount: 2))
        XCTAssertTrue(pageLinkPickerClaims(.down, matchCount: 1))
        XCTAssertTrue(pageLinkPickerClaims(.escape, matchCount: 1))
        XCTAssertFalse(pageLinkPickerClaims(.up, matchCount: 0))
        XCTAssertFalse(pageLinkPickerClaims(.down, matchCount: 0))
        XCTAssertTrue(pageLinkPickerClaims(.escape, matchCount: 0))
    }

    func testThePickerStateNamesItsHighlightedRow() {
        let first = document("A")
        let second = document("B")
        XCTAssertEqual(
            PageLinkPickerState(query: "", matches: [first, second], highlightedIndex: 1).highlighted?.id, second.id)
        XCTAssertNil(PageLinkPickerState(query: "z", matches: [], highlightedIndex: 0).highlighted)
    }

    func testPageLinkTitleAndRankingScrubBidiControlsNewlinesAndBoundLength() {
        let dirty = document("Plan\n2026\u{202E}\u{FFFC}\u{0007}!")
        XCTAssertEqual(pageLinkTitle(of: dirty), "Plan 2026 !")

        let strippedOnly = document("\u{202E}\u{FFFC}\u{2066}")
        XCTAssertEqual(pageLinkTitle(of: strippedOnly), "")

        let oversized = document(String(repeating: "a", count: 1_500))
        let clipped = pageLinkTitle(of: oversized)
        XCTAssertLessThanOrEqual(clipped.unicodeScalars.count, NativeInlineObject.defaultDisplayLimit + 1)
        XCTAssertTrue(clipped.hasSuffix("…"))

        let ranked = rankedPageLinkCandidates(
            query: "", documents: [strippedOnly, dirty, oversized], excluding: currentID)
        XCTAssertEqual(Set(ranked.map(\.id)), [strippedOnly.id, dirty.id, oversized.id])
    }

    /// **An untitled page is offered while nothing is typed**, which is where a page just created
    /// sits: leaving it out made it impossible to link to. It has no words to match, so a query
    /// does not find it.
    func testAnUntitledPageIsOfferedOnlyForAnEmptyQuery() {
        let untitled = document(nil, updatedAt: 100)
        let whitespace = document("   ", updatedAt: 50)
        let named = document("Plan 2026", updatedAt: 0)

        XCTAssertEqual(
            rankedPageLinkCandidates(
                query: "", documents: [untitled, whitespace, named], excluding: currentID
            ).map(\.id),
            [untitled.id, whitespace.id, named.id])
        XCTAssertEqual(
            rankedPageLinkCandidates(
                query: "plan", documents: [untitled, whitespace, named], excluding: currentID
            ).map(\.id),
            [named.id])
    }
}
