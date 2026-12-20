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

    /// A deleted document leaves the blank page behind it, as it did before the trail existed —
    /// but the pages opened around it are not thrown away with it.
    func testForgettingTheOpenPageLeavesTheRestOfTheTrailReachable() {
        var history = DocumentHistory()
        history.open(document(1))
        history.open(document(2))
        history.open(document(3))
        _ = history.back()
        _ = history.back()

        history.forget(document(1).id)

        XCTAssertNil(history.current, "the blank page, as a deleted document leaves the split view")
        XCTAssertEqual(history.entries.map(\.id), [document(2).id, document(3).id])
        XCTAssertNil(history.forward(), "nothing ahead of the blank page")
        XCTAssertEqual(history.back()?.id, document(3).id, "what is left stays reachable")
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
}
