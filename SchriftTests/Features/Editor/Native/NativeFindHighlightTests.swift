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

    /// `text` behind an inline page-link chip ("Roadmap"), written the way the engine writes one:
    /// find reads the chip as its title, the surface draws one placeholder character for it.
    private func stateWithChip(behind text: String, chip: NativeInlineObject? = nil) throws -> Data {
        let doc = YDoc(clientID: UInt(Self.seedClientID))
        defer { doc.destroy() }
        try doc.applyUpdate(
            YUpdateDecoder.decode(BlockNoteYjs.encode([paragraph("a", text)], clientID: Self.seedClientID)),
            origin: .localUser)
        let engine = DocumentEngine(doc: doc)
        defer { engine.detach() }
        let chip =
            chip
            ?? NativeInlineObject.interlink(
                docID: "11111111-1111-4111-8111-111111111111", blockID: "", title: "Roadmap", disabled: false,
                trigger: "/")
        _ = try engine.applyStructural(
            NativeEditCommand(
                id: UUID(), baseRevision: engine.revision, blockID: "a",
                kind: .insertInlineObject(chip, replacing: 0..<0))
        ) { _ in }
        return try YStateEncoder.encodeStateAsUpdate(doc)
    }

    /// The characters the tint covers, in the view's own text.
    private func tinted(_ session: NativeEditorSession) throws -> String {
        (session.textView.text as NSString).substring(with: try XCTUnwrap(session.textView.findHighlight))
    }

    /// A match after a chip — find reads the chip spelled out (its page title) while the surface
    /// shows one placeholder character, so the tint has to be mapped onto what is really there.
    func testAMatchAfterAChipTintsTheWordNotTheChipsSpelling() async throws {
        let harness = try await makeHarness(state: try stateWithChip(behind: "Alpha beta"))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        let only = try XCTUnwrap(blocks.first)

        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "alpha", matching: only.id))

        XCTAssertEqual(try tinted(session), "Alpha")
    }

    /// A query that matches the chip's own words tints the chip: it is the character on screen.
    func testAMatchInsideAChipTintsTheChip() async throws {
        let harness = try await makeHarness(state: try stateWithChip(behind: "Alpha beta"))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        let only = try XCTUnwrap(blocks.first)

        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "roadmap", matching: only.id))

        XCTAssertEqual(try tinted(session), AttributedDocumentProjection.attachmentCharacter)
    }

    /// A match that starts inside the chip's words still takes in the chip's one character.
    func testAMatchStartingMidChipTintsTheChip() async throws {
        let harness = try await makeHarness(state: try stateWithChip(behind: "Alpha beta"))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        let only = try XCTUnwrap(blocks.first)

        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "oadmap", matching: only.id))

        XCTAssertEqual(try tinted(session), AttributedDocumentProjection.attachmentCharacter)
    }

    /// A mention is a chip too: the words after it are tinted, not the mention's spelling.
    func testAMatchAfterAMentionTintsTheWord() async throws {
        let mention = NativeInlineObject.mention(userID: "u1", fullName: "Jane Doe")
        let harness = try await makeHarness(state: try stateWithChip(behind: "Alpha beta", chip: mention))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        let only = try XCTUnwrap(blocks.first)

        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "alpha", matching: only.id))

        XCTAssertEqual(try tinted(session), "Alpha")
    }

    /// A match inside a folded toggle is tinted once find's jump has unfolded it: the step asks for
    /// the tint before the jump, when the block is not laid out yet.
    func testAMatchInsideAFoldedToggleIsTintedAfterTheJumpUnfoldsIt() async throws {
        var toggle = heading("t", "Toggle title", toggle: true)
        toggle.children = [paragraph("kid", "Alpha inside")]
        let harness = try await makeHarness([paragraph("a", "Intro"), toggle])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        harness.view.frame = window.bounds
        window.addSubview(harness.view)
        window.isHidden = false
        harness.view.layoutIfNeeded()
        let blocks = await findBlocks(session)
        let kid = try XCTUnwrap(blocks.first { $0.text == "Alpha inside" })

        session.navigation.showFindHighlight(findHighlight(in: blocks, query: "alpha", matching: kid.id))
        XCTAssertNil(session.textView.findHighlight, "folded away: nothing is painted yet")

        let jumped = await session.navigation.jump(to: .block(kid.id))
        XCTAssertTrue(jumped)
        let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: "kid"))
        XCTAssertEqual(
            session.textView.findHighlight, NSRange(location: entry.range.location, length: 5),
            "the unfolded block's match is tinted")
    }

    /// Off the viewport, TextKit is not asked for rects: the tint waits for the pass that shows it.
    func testAMatchOutsideTheViewportDrawsNothing() async throws {
        let harness = try await makeHarness(
            (0..<40).map { paragraph("p\($0)", "Paragraph \($0) with enough words to wrap onto two lines here.") })
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        harness.view.frame = window.bounds
        window.addSubview(harness.view)
        window.isHidden = false
        harness.view.layoutIfNeeded()
        let layout = try XCTUnwrap(harness.view.textLayoutManager)
        // Laid out end to end, so the far block's rects exist and would be placed without the skip.
        layout.ensureLayout(for: layout.documentRange)
        let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: "p39"))
        let blocks = await findBlocks(session)
        let last = try XCTUnwrap(blocks.last)

        session.navigation.showFindHighlight(FindMatch(blockID: last.id, range: 0..<9))
        harness.view.layoutIfNeeded()
        XCTAssertTrue(harness.view.findHighlightView.tints.isEmpty, "off screen: nothing is placed")

        XCTAssertTrue(harness.view.scroll(toBlock: "p39", surface: session.surface))
        harness.view.setNeedsLayout()
        harness.view.layoutIfNeeded()
        let tint = try XCTUnwrap(harness.view.findHighlightView.tints.first, "scrolled to, the same pass places it")
        let alpha = try XCTUnwrap(tint.backgroundColor).cgColor.alpha
        XCTAssertGreaterThan(alpha, 0.1, "a mark the reader can see")
        XCTAssertLessThan(alpha, 0.4, "the tint lies over the word, which must show through")
        XCTAssertEqual(session.textView.findHighlight?.location, entry.range.location)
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
