import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// B4: find marks the word it stepped to, in the text itself, and the mark goes when find closes
/// or when the text it marked is edited — the three rules the sheet, the navigation and the
/// overlay share. Run over a real `NativeTextView` and a restored durable replica, so the tint is
/// checked in the very document offsets the view paints.
@MainActor
final class NativeFindHighlightTests: NativeEditingTestCase {
    /// The open document's blocks as find sees them (each with this open's `UUID`).
    private func findBlocks(_ session: NativeEditorSession) async -> [EditorBlock] {
        await session.navigation.refresh()
        return session.navigation.blocks
    }

    func testTheTintIsTheMatchsDocumentRange() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha beta"), paragraph("b", "Gamma delta")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        let second = try XCTUnwrap(blocks.last)

        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "delta", matching: second.id))

        let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: "b"))
        XCTAssertEqual(session.textView.findHighlight, NSRange(location: entry.range.location + 6, length: 5))
        XCTAssertEqual(session.navigation.findHighlight, session.textView.findHighlight, "what the view was given")
    }

    func testNothingMatchingTintsNothing() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha beta")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)

        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "missing", matching: nil))
        XCTAssertNil(session.textView.findHighlight)

        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "alpha", matching: nil))
        XCTAssertNotNil(session.textView.findHighlight)
        session.navigation.showFindHighlight(nil)
        XCTAssertNil(session.textView.findHighlight, "nil clears it")
    }

    func testAnEditClearsTheTint() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha beta")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "alpha", matching: nil))
        XCTAssertNotNil(session.textView.findHighlight)

        setSelection(harness, NSRange(location: try location(session, "a", 0), length: 0))
        harness.view.insertText("x")
        await harness.settle()

        XCTAssertNil(session.textView.findHighlight, "the words it marked moved")
        XCTAssertNil(session.navigation.findHighlight)
    }

    func testClosingFindClearsTheTint() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha beta")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        session.navigation.isOutlinePresented = true
        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "beta", matching: nil))
        XCTAssertNotNil(session.textView.findHighlight)

        session.navigation.isOutlinePresented = false
        XCTAssertNil(session.textView.findHighlight)
    }

    /// The sheet's own cadence: a step re-tints, and a query typed from nothing tints its first
    /// match — the rule the sheet calls on every step and every query.
    func testSteppingThroughMatchesTintsEachInTurn() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha one"), paragraph("b", "Beta alpha")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        let matches = findMatchingBlockIDs(in: blocks, query: "alpha")
        // Find's ids are this open's; the surface's are the document's.
        let documentIDs = [blocks[0].id: "a", blocks[1].id: "b"]

        XCTAssertEqual(matches.count, 2)
        var tints: [NSRange?] = []
        var current: Int?
        for _ in 0..<2 {
            let index = try XCTUnwrap(steppedMatchIndex(from: current, by: 1, count: matches.count))
            current = index
            session.navigation.showFindHighlight(
                findHighlight(in: blocks, query: "alpha", matching: matches[index]))
            let blockID = try XCTUnwrap(documentIDs[matches[index]])
            let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: blockID))
            let offset = try XCTUnwrap(["a": 0, "b": 5][blockID])
            tints.append(session.textView.findHighlight)
            XCTAssertEqual(
                session.textView.findHighlight, NSRange(location: entry.range.location + offset, length: 5))
        }
        XCTAssertNotEqual(tints[0], tints[1], "each match tints its own words")
    }
}
