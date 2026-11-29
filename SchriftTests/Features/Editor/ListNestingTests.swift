import XCTest

@testable import Schrift

/// Nested list items: the pure nesting rules in `EditorBlock.swift`.
@MainActor
final class ListNestingTests: XCTestCase {
    private func bullet(_ text: String, _ indent: Int = 0) -> EditorBlock {
        EditorBlock(kind: .bulletItem, text: text, indent: indent)
    }

    // MARK: - Normalization

    func testNormalizationClampsEachItemToOneLevelBelowTheItemAbove() {
        let blocks = [
            bullet("a", 3),
            bullet("b", 5),
            bullet("c", 1),
            EditorBlock(kind: .paragraph, text: "p", indent: 2),
            bullet("d", 2),
        ]
        XCTAssertEqual(normalizedListIndents(blocks).map(\.indent), [0, 1, 1, 0, 0])
    }

    func testNormalizationNeverExceedsTheMaximum() {
        let blocks = (0...(maxListIndent + 2)).map { bullet("\($0)", $0) }
        XCTAssertEqual(normalizedListIndents(blocks).last?.indent, maxListIndent)
    }

    // MARK: - Indent and outdent rules

    func testTheFirstItemOfAListCannotBeIndented() {
        let blocks = [EditorBlock(kind: .paragraph, text: "p"), bullet("a"), bullet("b")]
        XCTAssertFalse(canIndentListItem(at: 0, in: blocks))
        XCTAssertFalse(canIndentListItem(at: 1, in: blocks))
        XCTAssertTrue(canIndentListItem(at: 2, in: blocks))
    }

    func testAnItemCanGoAtMostOneLevelDeeperThanTheItemAbove() {
        let blocks = [bullet("a"), bullet("b", 1)]
        XCTAssertFalse(canIndentListItem(at: 1, in: blocks))
        XCTAssertTrue(canOutdentListItem(at: 1, in: blocks))
        XCTAssertFalse(canOutdentListItem(at: 0, in: blocks))
    }

    func testChildrenMoveWithTheirItem() {
        let blocks = [bullet("a"), bullet("b"), bullet("b.1", 1), bullet("b.1.1", 2), bullet("c")]
        XCTAssertEqual(shiftingListItem(at: 1, by: 1, in: blocks)?.map(\.indent), [0, 1, 2, 3, 0])
        let indented = [bullet("a"), bullet("b", 1), bullet("b.1", 2), bullet("c")]
        XCTAssertEqual(shiftingListItem(at: 1, by: -1, in: indented)?.map(\.indent), [0, 0, 1, 0])
    }

    /// Outdenting an item makes its later siblings its children, as BlockNote
    /// does: an item never jumps over the siblings below it.
    func testOutdentingAnItemAdoptsItsLaterSiblings() {
        let blocks = [bullet("a"), bullet("b", 1), bullet("c", 1)]
        XCTAssertEqual(shiftingListItem(at: 1, by: -1, in: blocks)?.map(\.indent), [0, 0, 1])
    }

    func testAShiftThatIsNotAllowedReturnsNil() {
        let blocks = [bullet("a"), EditorBlock(kind: .paragraph, text: "p")]
        XCTAssertNil(shiftingListItem(at: 0, by: 1, in: blocks))
        XCTAssertNil(shiftingListItem(at: 0, by: -1, in: blocks))
        XCTAssertNil(shiftingListItem(at: 1, by: 1, in: blocks))
    }

    // MARK: - Subtree extent and indent inset

    func testSubtreeEndCoversEveryDeeperItemUntilTheNextSibling() {
        let blocks = [bullet("a"), bullet("b"), bullet("b.1", 1), bullet("b.1.1", 2), bullet("c")]
        XCTAssertEqual(listSubtreeEnd(of: 1, in: blocks), 4)
        XCTAssertEqual(listSubtreeEnd(of: 2, in: blocks), 4)
        XCTAssertEqual(listSubtreeEnd(of: 3, in: blocks), 4)
        XCTAssertEqual(listSubtreeEnd(of: 0, in: blocks), 1)
    }

    func testSubtreeOfALeafItemIsJustItself() {
        let blocks = [bullet("a"), bullet("b")]
        XCTAssertEqual(listSubtreeEnd(of: 0, in: blocks), 1)
        XCTAssertEqual(listSubtreeEnd(of: 1, in: blocks), 2, "the last item ends at the array's end")
    }

    func testSubtreeStopsAtANonListBlockEvenIfItCarriesAnIndent() {
        let blocks = [bullet("a"), EditorBlock(kind: .paragraph, text: "p", indent: 1), bullet("b", 1)]
        XCTAssertEqual(listSubtreeEnd(of: 0, in: blocks), 1)
    }

    func testSubtreeExtendsToTheEndOfTheDocumentWhenNothingShallowerFollows() {
        let blocks = [bullet("a"), bullet("a.1", 1), bullet("a.2", 1)]
        XCTAssertEqual(listSubtreeEnd(of: 0, in: blocks), 3)
    }

    func testSubtreeMixesListKindsAtDeeperLevels() {
        let blocks = [
            bullet("a"), EditorBlock(kind: .checklistItem(checked: false), text: "t", indent: 1),
            EditorBlock(kind: .numberedItem, text: "n", indent: 1),
        ]
        XCTAssertEqual(listSubtreeEnd(of: 0, in: blocks), 3)
    }

    func testIndentInsetGrowsLinearlyPerLevelAndNeverGoesNegative() {
        XCTAssertEqual(EditorBlockMetrics.listIndentInset(0), 0)
        XCTAssertEqual(EditorBlockMetrics.listIndentInset(-3), 0)
        let one = EditorBlockMetrics.listIndentInset(1)
        XCTAssertGreaterThan(one, 0)
        XCTAssertEqual(EditorBlockMetrics.listIndentInset(2), one * 2)
        XCTAssertEqual(EditorBlockMetrics.listIndentInset(maxListIndent), one * CGFloat(maxListIndent))
    }

}
