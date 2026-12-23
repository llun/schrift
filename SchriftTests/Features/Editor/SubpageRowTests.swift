import XCTest

@testable import Schrift
@testable import SchriftCore

final class SubpageRowTests: XCTestCase {
    func testLabelOrdersTitleThenPendingDeleteThenSummaryThenPageCount() {
        let label = subpageRowAccessibilityLabel(
            title: "Meeting notes", summary: "Highlights", pageCountLabel: "3 pages", pendingDelete: true,
            pendingDeleteLabel: "Will be deleted")
        XCTAssertEqual(label, "Meeting notes, Will be deleted, Highlights, 3 pages")
    }

    func testTitleAloneIsTheWholeLabelWhenNothingElseApplies() {
        XCTAssertEqual(subpageRowAccessibilityLabel(title: "Plan", summary: nil), "Plan")
    }

    func testEmptySummaryAndNoPageCountAreOmitted() {
        XCTAssertEqual(subpageRowAccessibilityLabel(title: "Plan", summary: "", pageCountLabel: ""), "Plan")
    }

    func testPendingDeleteWithoutALocalizedPhraseAddsNothing() {
        XCTAssertEqual(
            subpageRowAccessibilityLabel(title: "Plan", summary: nil, pendingDelete: true),
            "Plan")
    }

    func testPendingDeletePhraseIsIgnoredWhenTheRowIsNotPendingDelete() {
        XCTAssertEqual(
            subpageRowAccessibilityLabel(
                title: "Plan", summary: nil, pendingDelete: false,
                pendingDeleteLabel: "Will be deleted"),
            "Plan")
    }

    /// The count is spoken as words: a bare number at the end of the label named nothing.
    func testThePageCountIsSpokenAfterTheSummary() {
        XCTAssertEqual(
            subpageRowAccessibilityLabel(title: "Plan", summary: "Q3", pageCountLabel: "2 pages"),
            "Plan, Q3, 2 pages")
        XCTAssertEqual(
            subpageRowAccessibilityLabel(title: "Plan", summary: nil, pageCountLabel: "2 pages"),
            "Plan, 2 pages")
    }
}
