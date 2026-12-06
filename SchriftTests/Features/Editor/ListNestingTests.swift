import XCTest

@testable import Schrift
@testable import SchriftCore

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

    // MARK: - Indent inset

    func testIndentInsetGrowsLinearlyPerLevelAndNeverGoesNegative() {
        XCTAssertEqual(EditorBlockMetrics.listIndentInset(0), 0)
        XCTAssertEqual(EditorBlockMetrics.listIndentInset(-3), 0)
        let one = EditorBlockMetrics.listIndentInset(1)
        XCTAssertGreaterThan(one, 0)
        XCTAssertEqual(EditorBlockMetrics.listIndentInset(2), one * 2)
        XCTAssertEqual(EditorBlockMetrics.listIndentInset(maxListIndent), one * CGFloat(maxListIndent))
    }
}
