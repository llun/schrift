import CoreGraphics
import UIKit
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

    func testAShortMenuOpenedAboveSitsOnTheLine() {
        let caret = CGRect(x: 220, y: 560, width: 2, height: 22)
        XCTAssertEqual(
            NativeSlashMenuAnchor.origin(caret: caret, container: container, height: 44).y, 560 - gutter - 44)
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

/// B14's other half: the caret the rule is given comes from the text view, which answers in the
/// document's content coordinates — the canvas places the menu in its visible space — and the
/// caret is read again on every layout pass so scrolling moves the menu with it. A real
/// `NativeTextView` in a window over a restored durable replica.
@MainActor
final class NativeSlashMenuCaretTests: NativeEditingTestCase {
    private func host(_ harness: Harness) throws {
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        harness.view.frame = window.bounds
        window.addSubview(harness.view)
        window.isHidden = false
        harness.view.layoutIfNeeded()
        // The view does not keep its window: without this it is gone at the first suspension.
        addTeardownBlock { @MainActor in window.isHidden = true }
    }

    private func long() -> [BlockNoteBlock] {
        (0..<40).map { index in
            paragraph("p\(index)", "Paragraph \(index) with enough words to wrap onto two lines here.")
        }
    }

    /// A caret at the end of a long document is on screen: the rect is the caret's place in the
    /// canvas, not its offset into the content the scroll moved under it.
    func testTheCaretIsMeasuredInCanvasSpace() async throws {
        let harness = try await makeHarness(long())
        addTeardownBlock { await harness.close() }
        try host(harness)
        XCTAssertTrue(harness.view.scroll(toBlock: "p39", surface: harness.session.surface))
        harness.view.layoutIfNeeded()
        setSelection(harness, NSRange(location: try location(harness.session, "p39", 0), length: 0))

        let caret = try XCTUnwrap(harness.input.slashMenuCaretRect)

        XCTAssertGreaterThan(harness.view.contentOffset.y, 100, "the view is scrolled to the last block")
        XCTAssertGreaterThanOrEqual(caret.minY, 0, "on screen, not at the document's offset")
        XCTAssertLessThanOrEqual(caret.maxY, harness.view.bounds.height)
    }

    /// Scrolling under an open menu moves the caret it is placed by: the layout pass the scroll
    /// causes reads it again.
    func testTheCaretFollowsTheScrollWhileTheMenuIsOpen() async throws {
        let harness = try await makeHarness(long())
        addTeardownBlock { await harness.close() }
        try host(harness)
        var read: [CGRect] = []
        harness.input.onSlashMenuCaretChange = { rect in
            if let rect { read.append(rect) }
        }
        harness.view.insertText("/")
        await harness.settle()
        XCTAssertEqual(harness.input.slashMenuQuery, "", "the menu is open on the empty query")
        harness.view.setNeedsLayout()
        harness.view.layoutIfNeeded()
        let first = try XCTUnwrap(read.last)

        harness.view.setContentOffset(CGPoint(x: 0, y: harness.view.contentOffset.y + 100), animated: false)
        harness.view.setNeedsLayout()
        harness.view.layoutIfNeeded()

        let moved = try XCTUnwrap(read.last)
        XCTAssertEqual(moved.minY, first.minY - 100, accuracy: 1, "the caret moved up with the scroll")
    }
}
