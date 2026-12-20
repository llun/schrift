import CoreGraphics
import XCTest

@testable import Schrift
@testable import SchriftCore

/// B14: on the Mac the slash menu opens at the caret instead of at the bottom of the window. The
/// rule is pure — the caret's rect and the canvas it sits in, in the same space — so the four
/// placements that matter (below, above, clamped at the top, clamped at the trailing edge) are
/// driven directly.
final class NativeSlashMenuAnchorTests: XCTestCase {
    private let container = CGRect(x: 0, y: 0, width: 800, height: 600)
    private var height: CGFloat { NativeSlashMenuAnchor.maxHeight }
    private var gutter: CGFloat { NativeSlashMenuAnchor.gutter }

    func testTheMenuOpensJustBelowTheCaretWhenItFits() {
        let caret = CGRect(x: 220, y: 100, width: 2, height: 22)

        XCTAssertEqual(
            NativeSlashMenuAnchor.origin(caret: caret, container: container),
            CGPoint(x: 220, y: 100 + 22 + gutter))
    }

    func testItOpensAboveTheCaretWhenThereIsNoRoomBelow() {
        let caret = CGRect(x: 220, y: 520, width: 2, height: 22)

        XCTAssertEqual(
            NativeSlashMenuAnchor.origin(caret: caret, container: container),
            CGPoint(x: 220, y: 520 - gutter - height), "above the line, not off the bottom edge")
    }

    func testItNeverLeavesTheCanvasSideways() {
        // A caret past the trailing edge (a wide line): the menu slides in, never out.
        XCTAssertEqual(
            NativeSlashMenuAnchor.origin(caret: CGRect(x: 780, y: 40, width: 2, height: 22), container: container).x,
            800 - NativeSlashMenuAnchor.width)
    }

    func testACanvasShorterThanTheMenuKeepsItAtTheTop() {
        // Neither below nor above fits: the top edge wins, so the first rows stay readable.
        let short = CGRect(x: 0, y: 0, width: 400, height: height - 40)

        XCTAssertEqual(
            NativeSlashMenuAnchor.origin(caret: CGRect(x: 20, y: 4, width: 2, height: 22), container: short).y, 0)
    }
}
