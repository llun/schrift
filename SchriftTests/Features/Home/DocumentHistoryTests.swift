import XCTest

@testable import Schrift
@testable import SchriftCore

/// The regular-width split view replaces the page rather than pushing it, so Back and Forward are
/// the only way to a document a link took the user away from. These are the rules of that trail.
@MainActor
final class DocumentHistoryTests: XCTestCase {
    private func document(_ id: Int, title: String? = nil) -> Document {
        Document(
            id: UUID(uuidString: "00000000-0000-4000-8000-\(String(format: "%012d", id))")!,
            title: title ?? "Document \(id)", excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: false, depth: 1, numchild: 0,
            path: String(format: "%04d", id), createdAt: Date(timeIntervalSince1970: 0),
            updatedAt: Date(timeIntervalSince1970: 0), userRole: nil, creator: nil)
    }

    func testAFreshTrailHasNothingToGoBackOrForwardTo() {
        var history = DocumentHistory()
        XCTAssertNil(history.current)
        XCTAssertFalse(history.canGoBack)
        XCTAssertFalse(history.canGoForward)
        XCTAssertNil(history.back())
        XCTAssertNil(history.forward())
    }

    func testBackReturnsToThePageALinkWasFollowedFrom() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        XCTAssertEqual(history.current?.id, document(2).id)
        XCTAssertTrue(history.canGoBack)
        XCTAssertFalse(history.canGoForward)

        XCTAssertEqual(history.back()?.id, document(1).id)
        XCTAssertEqual(history.current?.id, document(1).id)
        XCTAssertFalse(history.canGoBack)
        XCTAssertTrue(history.canGoForward)

        XCTAssertEqual(history.forward()?.id, document(2).id)
        XCTAssertFalse(history.canGoForward, "the end of the trail")
    }

    func testOpeningAnotherPageAfterGoingBackDropsTheEntriesAhead() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        history.open(document(3))
        _ = history.back()
        _ = history.back()
        XCTAssertEqual(history.current?.id, document(1).id)
        XCTAssertTrue(history.canGoForward)

        history.open(document(4))
        XCTAssertEqual(history.current?.id, document(4).id)
        XCTAssertTrue(history.canGoBack)
        XCTAssertFalse(history.canGoForward, "the entries ahead of the open page are gone")
        XCTAssertEqual(history.back()?.id, document(1).id)
    }

    /// A row opened again — the same page chosen from the list, or a rename reaching it — is not a
    /// step: the trail keeps one entry for it and its place in the trail.
    func testReopeningTheOpenPageRefreshesItsRowWithoutAddingAStep() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        _ = history.back()

        history.open(document(1, title: "Renamed"))

        XCTAssertEqual(history.entries.map(\.id), [document(1).id, document(2).id])
        XCTAssertEqual(history.current?.title, "Renamed")
        XCTAssertFalse(history.canGoBack)
        XCTAssertTrue(history.canGoForward, "the entry ahead is still there")
    }

    /// A deleted document leaves the blank page where it stood, as it did before the trail existed:
    /// Back reaches the page it was opened from, Forward the page after it.
    func testForgettingTheOpenPageLeavesTheBlankPageWhereItStood() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        history.open(document(3))
        _ = history.back()

        history.forget(document(2).id)

        XCTAssertNil(history.current, "the blank page, as a deleted document leaves the split view")
        XCTAssertEqual(history.entries.map(\.id), [document(1).id, document(3).id])
        XCTAssertTrue(history.canGoForward)
        XCTAssertEqual(history.back()?.id, document(1).id, "Back reaches the page it was opened from")
        XCTAssertEqual(history.forward()?.id, document(3).id)
    }

    func testForgettingTheFirstOpenPageLeavesNothingBehindIt() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        _ = history.back()

        history.forget(document(1).id)

        XCTAssertNil(history.current)
        XCTAssertFalse(history.canGoBack)
        XCTAssertEqual(history.forward()?.id, document(2).id)
    }

    /// A page opened twice goes from the trail entirely, so neither Back nor Forward reopens it.
    func testForgettingAPageOpenedTwiceRemovesEveryEntryOfIt() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        history.open(document(1))

        history.forget(document(1).id)

        XCTAssertEqual(history.entries.map(\.id), [document(2).id])
        XCTAssertNil(history.current)
        XCTAssertEqual(history.back()?.id, document(2).id)
        XCTAssertFalse(history.canGoForward)
        history.open(document(3))
        XCTAssertEqual(history.entries.map(\.id), [document(2).id, document(3).id])
    }

    /// Removing a page between two entries of another leaves no Back step that goes nowhere.
    func testForgettingThePageBetweenTwoEntriesOfAnotherMergesThem() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        history.open(document(1))
        history.open(document(3))

        history.forget(document(2).id)

        XCTAssertEqual(history.entries.map(\.id), [document(1).id, document(3).id])
        XCTAssertEqual(history.current?.id, document(3).id)
        XCTAssertEqual(history.back()?.id, document(1).id)
        XCTAssertFalse(history.canGoBack)
    }

    func testForgettingAPageBehindTheOpenOneKeepsTheOpenDocumentOpen() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        history.open(document(3))
        _ = history.back()

        history.forget(document(1).id)

        XCTAssertEqual(history.current?.id, document(2).id)
        XCTAssertFalse(history.canGoBack)
        XCTAssertTrue(history.canGoForward)
        XCTAssertEqual(history.forward()?.id, document(3).id)
    }

    func testForgettingAPageAheadOfTheOpenOneLeavesTheOpenDocumentOpen() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        _ = history.back()

        history.forget(document(2).id)

        XCTAssertEqual(history.current?.id, document(1).id)
        XCTAssertFalse(history.canGoForward)
        XCTAssertEqual(history.entries.map(\.id), [document(1).id])
    }

    /// Several merges before the open page: the blank page still lands between what stood
    /// behind it and what stood ahead.
    func testForgettingAnOpenPageAfterSeveralMergesKeepsBackAndForwardInOrder() {
        var history = DocumentHistory()
        for id in [1, 2, 1, 2, 1, 2, 3] { history.open(document(id)) }
        _ = history.back()  // the third copy of 2

        history.forget(document(2).id)

        XCTAssertEqual(history.entries.map(\.id), [document(1).id, document(3).id])
        XCTAssertNil(history.current)
        XCTAssertTrue(history.canGoForward)
        XCTAssertEqual(history.back()?.id, document(1).id)
        XCTAssertEqual(history.forward()?.id, document(3).id)
    }

    /// The open page merging into the copy before it stays the open page.
    func testForgettingAPageBehindTheOpenOneThatMergesItKeepsItOpen() {
        var history = DocumentHistory()
        for id in [1, 2, 1, 3] { history.open(document(id)) }
        _ = history.back()  // the second copy of 1

        history.forget(document(2).id)

        XCTAssertEqual(history.current?.id, document(1).id)
        XCTAssertEqual(history.forward()?.id, document(3).id)
    }

    func testBackAndForwardShowWhereThePageHasRoomForThem() {
        XCTAssertTrue(showsDocumentHistory(isMac: true, isPad: false, hasRegularHeight: false))
        XCTAssertTrue(showsDocumentHistory(isMac: false, isPad: true, hasRegularHeight: false))
        XCTAssertTrue(
            showsDocumentHistory(isMac: false, isPad: false, hasRegularHeight: true), "an unfolded iPhone Duo")
        XCTAssertFalse(
            showsDocumentHistory(isMac: false, isPad: false, hasRegularHeight: false), "a large iPhone in landscape")
    }
}
