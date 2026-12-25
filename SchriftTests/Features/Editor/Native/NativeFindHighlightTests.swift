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

    /// Maps `query` in `blocks` to a `FindHighlights` targeting `index` (defaulting to the first).
    private func highlights(
        in blocks: [EditorBlock], query: String, cardBlockIDs: Set<UUID> = [], current index: Int? = 0
    ) -> FindHighlights {
        let matches = findMatches(in: blocks, query: query, cardBlockIDs: cardBlockIDs)
        guard !matches.isEmpty else { return .empty }
        let resolved = index.flatMap { matches.indices.contains($0) ? $0 : nil }
        return FindHighlights(matches: matches, currentIndex: resolved)
    }

    func testTheTintIsTheMatchsDocumentRange() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha beta"), paragraph("b", "Gamma delta")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)

        session.navigation.showFindHighlights(highlights(in: blocks, query: "delta"))

        let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: "b"))
        let expected = NSRange(location: entry.range.location + 6, length: 5)
        XCTAssertEqual(session.textView.findHighlights.ranges, [expected])
        XCTAssertEqual(session.textView.findHighlights.currentRange, expected)
        XCTAssertEqual(session.navigation.findHighlights, session.textView.findHighlights, "what the view was given")
    }

    func testNothingMatchingTintsNothing() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha beta")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)

        session.navigation.showFindHighlights(highlights(in: blocks, query: "missing"))
        XCTAssertEqual(session.textView.findHighlights, .empty)

        session.navigation.showFindHighlights(highlights(in: blocks, query: "alpha"))
        XCTAssertFalse(session.textView.findHighlights.ranges.isEmpty)
        session.navigation.showFindHighlights(.empty)
        XCTAssertEqual(session.textView.findHighlights, .empty, "empty clears it")
    }

    func testAnEditClearsTheTint() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha beta")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        session.navigation.showFindHighlights(highlights(in: blocks, query: "alpha"))
        XCTAssertFalse(session.textView.findHighlights.ranges.isEmpty)

        setSelection(harness, NSRange(location: try location(session, "a", 0), length: 0))
        harness.view.insertText("x")
        await harness.settle()

        XCTAssertEqual(session.textView.findHighlights, .empty, "the words it marked moved")
        XCTAssertEqual(session.navigation.findHighlights, .empty)
    }

    func testClosingFindClearsTheTint() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha beta")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        session.navigation.isOutlinePresented = true
        session.navigation.showFindHighlights(highlights(in: blocks, query: "beta"))
        XCTAssertFalse(session.textView.findHighlights.ranges.isEmpty)

        session.navigation.isOutlinePresented = false
        XCTAssertEqual(session.textView.findHighlights, .empty)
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

    /// The characters the current tint covers, in the view's own text.
    private func tinted(_ session: NativeEditorSession) throws -> String {
        (session.textView.text as NSString).substring(with: try XCTUnwrap(session.textView.findHighlights.currentRange))
    }

    /// A match after a chip — find reads the chip spelled out (its page title) while the surface
    /// shows one placeholder character, so the tint has to be mapped onto what is really there.
    func testAMatchAfterAChipTintsTheWordNotTheChipsSpelling() async throws {
        let harness = try await makeHarness(state: try stateWithChip(behind: "Alpha beta"))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)

        session.navigation.showFindHighlights(highlights(in: blocks, query: "alpha"))

        XCTAssertEqual(try tinted(session), "Alpha")
    }

    /// A query that matches the chip's own words tints the chip: it is the character on screen.
    func testAMatchInsideAChipTintsTheChip() async throws {
        let harness = try await makeHarness(state: try stateWithChip(behind: "Alpha beta"))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)

        session.navigation.showFindHighlights(highlights(in: blocks, query: "roadmap"))

        XCTAssertEqual(try tinted(session), AttributedDocumentProjection.attachmentCharacter)
    }

    /// A match that starts inside the chip's words still takes in the chip's one character.
    func testAMatchStartingMidChipTintsTheChip() async throws {
        let harness = try await makeHarness(state: try stateWithChip(behind: "Alpha beta"))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)

        session.navigation.showFindHighlights(highlights(in: blocks, query: "oadmap"))

        XCTAssertEqual(try tinted(session), AttributedDocumentProjection.attachmentCharacter)
    }

    /// A mention is a chip too: the words after it are tinted, not the mention's spelling.
    func testAMatchAfterAMentionTintsTheWord() async throws {
        let mention = NativeInlineObject.mention(userID: "u1", fullName: "Jane Doe")
        let harness = try await makeHarness(state: try stateWithChip(behind: "Alpha beta", chip: mention))
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)

        session.navigation.showFindHighlights(highlights(in: blocks, query: "alpha"))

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
        let matches = findMatches(in: blocks, query: "alpha")
        let match = try XCTUnwrap(matches.first)

        session.navigation.showFindHighlights(FindHighlights(matches: matches, currentIndex: 0))
        XCTAssertEqual(session.textView.findHighlights, .empty, "folded away: nothing is painted yet")

        let jumped = await session.navigation.jump(to: .match(match))
        XCTAssertTrue(jumped)
        let entry = try XCTUnwrap(session.surface.rangeIndex.entry(for: "kid"))
        XCTAssertEqual(
            session.textView.findHighlights.currentRange, NSRange(location: entry.range.location, length: 5),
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

        session.navigation.showFindHighlights(
            FindHighlights(matches: [FindMatch(blockID: last.id, range: 0..<9)], currentIndex: 0))
        harness.view.layoutIfNeeded()
        XCTAssertTrue(harness.view.findHighlightView.tints.isEmpty, "off screen: nothing is placed")

        XCTAssertTrue(harness.view.scroll(toBlock: "p39", surface: session.surface))
        harness.view.setNeedsLayout()
        harness.view.layoutIfNeeded()
        let tint = try XCTUnwrap(
            harness.view.findHighlightView.currentTints.first, "scrolled to, the same pass places it")
        let alpha = try XCTUnwrap(tint.backgroundColor).cgColor.alpha
        XCTAssertGreaterThan(alpha, 0.1, "a mark the reader can see")
        XCTAssertLessThan(alpha, 0.45, "the tint lies over the word, which must show through")
        XCTAssertGreaterThan(tint.layer.borderWidth, 0, "the current match has a non-colour outline too")
        XCTAssertEqual(session.textView.findHighlights.currentRange?.location, entry.range.location)
    }

    /// Every match in view is tinted, and the current one is visibly stronger (fill and outline).
    func testEveryVisibleMatchIsMarkedAndTheCurrentOneIsStronger() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha one alpha two alpha")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        harness.view.frame = window.bounds
        window.addSubview(harness.view)
        window.isHidden = false
        harness.view.layoutIfNeeded()
        let blocks = await findBlocks(session)
        let matches = findMatches(in: blocks, query: "alpha")
        XCTAssertEqual(matches.count, 3)

        session.navigation.showFindHighlights(FindHighlights(matches: matches, currentIndex: 1))
        harness.view.layoutIfNeeded()

        let overlay = harness.view.findHighlightView
        XCTAssertEqual(overlay.tints.count, 3, "all three visible occurrences are marked")
        XCTAssertEqual(overlay.currentTints.count, 1, "one occurrence is the current match")
        let current = try XCTUnwrap(overlay.currentTints.first)
        let others = overlay.tints.filter { $0 !== current }
        XCTAssertEqual(others.count, 2)
        let currentAlpha = try XCTUnwrap(current.backgroundColor).cgColor.alpha
        let otherAlpha = try XCTUnwrap(try XCTUnwrap(others.first).backgroundColor).cgColor.alpha
        XCTAssertGreaterThan(currentAlpha, otherAlpha, "the current match is tinted stronger")
        XCTAssertGreaterThan(current.layer.borderWidth, 0, "the current match has an outline")
        XCTAssertTrue(others.allSatisfy { $0.layer.borderWidth == 0 }, "non-current matches have no outline")

        // Stepping to the third match moves the stronger highlight without dropping the other two.
        let beforeFrame = current.frame
        session.navigation.showFindHighlights(FindHighlights(matches: matches, currentIndex: 2))
        harness.view.layoutIfNeeded()
        XCTAssertEqual(overlay.tints.count, 3)
        XCTAssertEqual(overlay.currentTints.count, 1)
        XCTAssertNotEqual(try XCTUnwrap(overlay.currentTints.first).frame, beforeFrame)
    }

    /// A document with many matches only lays out and creates views for those on screen.
    func testOnlyMatchesInsideTheViewportCreateViews() async throws {
        let harness = try await makeHarness(
            (0..<80).map { paragraph("p\($0)", "Paragraph \($0) has alpha and enough words to wrap onto two lines.") })
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        harness.view.frame = window.bounds
        window.addSubview(harness.view)
        window.isHidden = false
        harness.view.layoutIfNeeded()
        let layout = try XCTUnwrap(harness.view.textLayoutManager)
        layout.ensureLayout(for: layout.documentRange)
        let blocks = await findBlocks(session)
        let matches = findMatches(in: blocks, query: "alpha")
        XCTAssertEqual(matches.count, 80)

        session.navigation.showFindHighlights(FindHighlights(matches: matches, currentIndex: 0))
        harness.view.layoutIfNeeded()

        XCTAssertEqual(session.textView.findHighlights.ranges.count, 80)
        XCTAssertGreaterThan(harness.view.findHighlightView.tints.count, 0)
        XCTAssertLessThan(
            harness.view.findHighlightView.tints.count, matches.count,
            "off-screen matches never create views")
    }

    /// One paragraph far taller than the screen is a single TextKit fragment: only its lines on
    /// screen are marked, at the top and after scrolling into it.
    func testAParagraphTallerThanTheScreenMarksOnlyItsLinesOnScreen() async throws {
        let harness = try await makeHarness([
            paragraph("long", String(repeating: "alpha and enough other words to fill the line, ", count: 400))
        ])
        addTeardownBlock { await harness.close() }
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        harness.view.frame = window.bounds
        window.addSubview(harness.view)
        window.isHidden = false
        harness.view.layoutIfNeeded()
        let matches = findMatches(in: await findBlocks(harness.session), query: "alpha")
        XCTAssertEqual(matches.count, 400)

        for index in [0, 200] {
            harness.session.navigation.showFindHighlights(FindHighlights(matches: matches, currentIndex: index))
            let scrolled = await harness.session.navigation.jump(to: .match(matches[index]))
            XCTAssertTrue(scrolled)
            harness.view.layoutIfNeeded()
            let overlay = harness.view.findHighlightView
            XCTAssertFalse(overlay.currentTints.isEmpty, "match \(index) is marked")
            XCTAssertGreaterThan(overlay.tints.count, 3)
            XCTAssertLessThan(overlay.tints.count, 60)
        }

        // Scrolled past its end (a footer, the keyboard's room) none of its lines is on screen.
        harness.view.contentInset.bottom = 900
        harness.view.contentOffset.y = harness.view.contentSize.height + 5
        harness.view.layoutIfNeeded()
        XCTAssertTrue(harness.view.findHighlightView.tints.isEmpty)
    }

    /// Folding or unfolding a section behind the open sheet: the marks follow what is on the page.
    func testFoldingAToggleMovesItsMarksWithIt() async throws {
        let harness = try await makeHarness([
            BlockNoteBlock(
                node: "toggleListItem", props: Self.paragraphProps, runs: [InlineRun("Title")], id: "t",
                children: [paragraph("c1", "alpha inside")]),
            paragraph("after", "alpha after"),
        ])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let matches = findMatches(in: await findBlocks(session), query: "alpha")
        XCTAssertEqual(matches.count, 2)
        session.navigation.showFindHighlights(FindHighlights(matches: matches, currentIndex: 1))
        XCTAssertEqual(session.textView.findHighlights.ranges.count, 1, "the folded one waits")

        session.surface.reveal("c1")
        XCTAssertEqual(session.textView.findHighlights.ranges.count, 2)
        XCTAssertEqual(session.textView.findHighlights.currentIndex, 1, "the current match is still the second")

        session.surface.setExpanded("t", false)
        XCTAssertEqual(session.textView.findHighlights.ranges.count, 1, "folded again, its mark goes")
        XCTAssertEqual(session.textView.findHighlights.currentIndex, 0)
    }

    func testTheStepperAndVoiceOverNameThePositionAmongAllMatches() {
        let loc = LocalizationStore(userDefaults: InMemoryUserDefaults())
        loc.language = .english
        XCTAssertEqual(findPositionText(position: 2, count: 5, loc: loc), "3 of 5")
        XCTAssertEqual(findPositionText(position: nil, count: 0, loc: loc), loc[.outline_no_matches])
    }

    /// The sheet's own cadence: stepping moves the current highlight through every occurrence in
    /// document order while keeping all matches marked.
    func testSteppingThroughMatchesTintsEachInTurn() async throws {
        let harness = try await makeHarness([paragraph("a", "Alpha one alpha two"), paragraph("b", "Beta alpha")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let blocks = await findBlocks(session)
        let matches = findMatches(in: blocks, query: "alpha")
        let entryA = try XCTUnwrap(session.surface.rangeIndex.entry(for: "a"))
        let entryB = try XCTUnwrap(session.surface.rangeIndex.entry(for: "b"))
        let expected = [
            NSRange(location: entryA.range.location, length: 5),
            NSRange(location: entryA.range.location + 10, length: 5),
            NSRange(location: entryB.range.location + 5, length: 5),
        ]

        XCTAssertEqual(matches.count, 3)
        var current: Int?
        for step in 0..<3 {
            let index = try XCTUnwrap(steppedMatchIndex(from: current, by: 1, count: matches.count))
            current = index
            session.navigation.showFindHighlights(FindHighlights(matches: matches, currentIndex: index))
            XCTAssertEqual(session.textView.findHighlights.ranges, expected, "all matches stay marked")
            XCTAssertEqual(session.textView.findHighlights.currentRange, expected[step])
        }
    }
}
