import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class ReadingRhythmTests: XCTestCase {
    private let largeTraits = UITraitCollection(preferredContentSizeCategory: .large)

    // MARK: - Helpers

    private func block(
        _ id: String, _ node: String, _ text: String = "Sample text", props: [ProjectedProp] = []
    ) -> BlockSnapshot {
        BlockSnapshot(id: id, node: node, props: props, runs: [InlineRun(text)])
    }

    private func heading(_ id: String, level: Int, _ text: String = "Heading") -> BlockSnapshot {
        block(id, "heading", text, props: [ProjectedProp(key: "level", value: .int(level))])
    }

    private func paragraphStyle(
        in attributed: NSAttributedString, blockID: String, blocks: [BlockSnapshot],
        file: StaticString = #filePath, line: UInt = #line
    ) throws -> (style: NSParagraphStyle, font: UIFont) {
        let index = ProjectionRangeIndex(blocks: blocks)
        let entry = try XCTUnwrap(index.entry(for: blockID), "missing block \(blockID)", file: file, line: line)
        let attrs = attributed.attributes(at: entry.range.location, effectiveRange: nil)
        let style = try XCTUnwrap(attrs[.paragraphStyle] as? NSParagraphStyle, file: file, line: line)
        let font = try XCTUnwrap(attrs[.font] as? UIFont, file: file, line: line)
        return (style, font)
    }

    // MARK: - Token invariants

    /// Body line height sits around 1.4x (within 1.35...1.5) across iOS, Mac and Dynamic Type sizes.
    func testBodyLineHeightTokenAndComputedMetricsStayInIntentRange() {
        XCTAssertTrue(
            (1.35...1.5).contains(EditorBlockMetrics.bodyLineHeightMultiple),
            "bodyLineHeightMultiple must be within 1.35...1.5")

        let iosSpec = TypographySpec(
            size: DocsTypographySpec.documentSize(17, mac: false), weight: .regular, textStyle: .body)
        let macSpec = TypographySpec(
            size: DocsTypographySpec.documentSize(17, mac: true), weight: .regular, textStyle: .body)
        let a11yTraits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraLarge)

        for (label, font) in [
            ("iOS body", DocsDocumentFont.uiFont(iosSpec, compatibleWith: largeTraits)),
            ("Mac body", DocsDocumentFont.uiFont(macSpec, compatibleWith: largeTraits)),
            ("a11y body", DocsDocumentFont.uiFont(DocsTypographySpec.body, compatibleWith: a11yTraits)),
        ] {
            let leading = EditorBlockMetrics.leading(for: font, multiple: EditorBlockMetrics.bodyLineHeightMultiple)
            let ratio = (font.lineHeight + leading) / font.pointSize
            XCTAssertTrue((1.35...1.5).contains(ratio), "\(label) ratio \(ratio) outside 1.35...1.5")
            XCTAssertGreaterThan(leading, 0, "\(label) adds leading beyond the font's default")
        }
    }

    /// Headings have more space above than below (at least 1.5x) and step down from H1 to H3.
    func testHeadingSpacingTokensGiveMoreSpaceAboveThanBelow() {
        let below = EditorBlockMetrics.headingSpacingAfter
        let h1 = EditorBlockMetrics.headingSpacingBefore(level: 1)
        let h2 = EditorBlockMetrics.headingSpacingBefore(level: 2)
        let h3 = EditorBlockMetrics.headingSpacingBefore(level: 3)

        XCTAssertGreaterThan(below, 0)
        XCTAssertLessThan(below, EditorBlockMetrics.blockSpacing, "headings sit closer to what they introduce")
        XCTAssertGreaterThan(h1, h2)
        XCTAssertGreaterThan(h2, h3)
        for (level, above) in [(1, h1), (2, h2), (3, h3)] {
            XCTAssertGreaterThanOrEqual(
                above, below * 1.5, "H\(level) space above (\(above)) must be at least 1.5x space below (\(below))")
        }
    }

    /// Consecutive list items carry a small gap (~4pt), strictly smaller than paragraph spacing.
    func testListItemSpacingTokenIsSmallAndSmallerThanParagraphGap() {
        XCTAssertEqual(EditorBlockMetrics.listItemSpacing, DocsSpacing.space3xs)
        XCTAssertTrue((3...6).contains(EditorBlockMetrics.listItemSpacing))
        XCTAssertLessThan(EditorBlockMetrics.listItemSpacing, EditorBlockMetrics.blockSpacing)
    }

    // MARK: - Projection paragraph styles

    /// Body paragraphs, list items and quotes carry ~1.4x line height as line spacing;
    /// code blocks keep their natural line height.
    func testProjectionAppliesBodyLineHeightAndLeavesCodeNatural() throws {
        let blocks = [
            block("p", "paragraph", "Body paragraph."),
            block("b", "bulletListItem", "Bullet item."),
            block("n", "numberedListItem", "Numbered item."),
            block("c", "checkListItem", "Checklist item."),
            block("q", "quote", "Quoted prose."),
            block("code", "codeBlock", "let x = 1"),
        ]
        let projected = AttributedDocumentProjection.attributedString(blocks: blocks, traits: largeTraits)

        for id in ["p", "b", "n", "c", "q"] {
            let (style, font) = try paragraphStyle(in: projected, blockID: id, blocks: blocks)
            XCTAssertEqual(
                style.lineSpacing,
                EditorBlockMetrics.leading(for: font, multiple: EditorBlockMetrics.bodyLineHeightMultiple), "\(id)")
            let ratio = (font.lineHeight + style.lineSpacing) / font.pointSize
            XCTAssertTrue((1.35...1.5).contains(ratio), "\(id) ratio \(ratio) outside 1.35...1.5")
            XCTAssertEqual(style.minimumLineHeight, 0, "\(id): a pinned line height skews TextKit 2's estimates")
            XCTAssertEqual(style.maximumLineHeight, 0, "\(id): a pinned line height skews TextKit 2's estimates")
        }

        let (codeStyle, _) = try paragraphStyle(in: projected, blockID: "code", blocks: blocks)
        XCTAssertEqual(codeStyle.lineSpacing, 0, "code blocks keep their natural line height")
    }

    /// Headings carry more total space above than below (at least 1.5x), except at index 0
    /// where the document header already supplies `headerToBodySpacing`.
    func testProjectionAppliesHeadingSpacingBeforeAndAfter() throws {
        let blocks = [
            heading("h1-first", level: 1, "Opening"),
            block("p1", "paragraph", "Intro"),
            heading("h1", level: 1, "Section 1"),
            block("p2", "paragraph", "Body 1"),
            heading("h2", level: 2, "Section 2"),
            block("p3", "paragraph", "Body 2"),
            heading("h3", level: 3, "Section 3"),
            block("p4", "paragraph", "Body 3"),
        ]
        let projected = AttributedDocumentProjection.attributedString(blocks: blocks, traits: largeTraits)

        let (firstStyle, _) = try paragraphStyle(in: projected, blockID: "h1-first", blocks: blocks)
        XCTAssertEqual(firstStyle.paragraphSpacingBefore, 0, "first heading sits flush under headerToBodySpacing")
        XCTAssertEqual(firstStyle.paragraphSpacing, EditorBlockMetrics.headingSpacingAfter)

        for (prevID, headingID, level) in [("p1", "h1", 1), ("p2", "h2", 2), ("p3", "h3", 3)] {
            let (prevStyle, _) = try paragraphStyle(in: projected, blockID: prevID, blocks: blocks)
            let (headStyle, _) = try paragraphStyle(in: projected, blockID: headingID, blocks: blocks)
            let totalAbove = prevStyle.paragraphSpacing + headStyle.paragraphSpacingBefore
            XCTAssertEqual(
                totalAbove, EditorBlockMetrics.headingSpacingBefore(level: level),
                "H\(level) total gap above matches token")
            XCTAssertEqual(headStyle.paragraphSpacing, EditorBlockMetrics.headingSpacingAfter)
            XCTAssertGreaterThanOrEqual(
                totalAbove, headStyle.paragraphSpacing * 1.5, "H\(level) has >= 1.5x space above vs below")
        }
    }

    /// Consecutive list items use `listItemSpacing` between them, while the last list item
    /// restores `blockSpacing` before the following paragraph.
    func testProjectionTightensConsecutiveListItemsAndRestoresGapAfterRun() throws {
        let blocks = [
            block("p0", "paragraph", "Before"),
            block("l1", "bulletListItem", "One"),
            block("l2", "bulletListItem", "Two"),
            block("l3", "checkListItem", "Three"),
            block("p1", "paragraph", "After"),
        ]
        let projected = AttributedDocumentProjection.attributedString(blocks: blocks, traits: largeTraits)

        let (p0, _) = try paragraphStyle(in: projected, blockID: "p0", blocks: blocks)
        let (l1, _) = try paragraphStyle(in: projected, blockID: "l1", blocks: blocks)
        let (l2, _) = try paragraphStyle(in: projected, blockID: "l2", blocks: blocks)
        let (l3, _) = try paragraphStyle(in: projected, blockID: "l3", blocks: blocks)

        XCTAssertEqual(p0.paragraphSpacing, EditorBlockMetrics.blockSpacing)
        XCTAssertEqual(l1.paragraphSpacing, EditorBlockMetrics.listItemSpacing)
        XCTAssertEqual(l2.paragraphSpacing, EditorBlockMetrics.listItemSpacing)
        XCTAssertEqual(
            l3.paragraphSpacing, EditorBlockMetrics.blockSpacing, "gap after list run returns to blockSpacing")
    }

    /// Incremental surface patches (inserting/removing/retyping blocks) refresh neighbour spacing
    /// so storage always stays equal to a fresh projection.
    func testIncrementalPatchesKeepNeighbourSpacingEqualToFreshProjection() {
        let initial = [
            block("p1", "paragraph", "Intro"),
            heading("h2", level: 2, "Section"),
            block("l1", "bulletListItem", "First"),
            block("p2", "paragraph", "Outro"),
        ]
        let surface = NativeTextSurface(blocks: initial, storage: NativeTextView().textStorage, traits: largeTraits)

        func assertStorageMatchesFresh(_ label: String, file: StaticString = #filePath, line: UInt = #line) {
            let fresh = AttributedDocumentProjection.attributedString(
                blocks: surface.blocks, traits: surface.traits, labels: surface.labels,
                geometry: surface.attachmentGeometry)
            XCTAssertTrue(surface.storage.isEqual(to: fresh), label, file: file, line: line)
        }

        // Insert a second list item after l1 -> l1's paragraphSpacing tightens to listItemSpacing.
        surface.applyPatch(
            BlockPatch([.insert(after: "l1", blocks: [block("l2", "bulletListItem", "Second")])], origin: .localUser))
        assertStorageMatchesFresh("after inserting second list item")

        // Remove p1 so h2 moves to index 0 -> h2's paragraphSpacingBefore drops to 0.
        surface.applyPatch(BlockPatch([.remove(blockIDs: ["p1"])], origin: .localUser))
        assertStorageMatchesFresh("after removing paragraph before heading")

        // Convert l2 into a paragraph -> l1's paragraphSpacing expands back to blockSpacing.
        surface.applyPatch(
            BlockPatch(
                [.replaceBlock(blockID: "l2", block: block("l2", "paragraph", "Second"))], origin: .localUser))
        assertStorageMatchesFresh("after converting list item to paragraph")

        // A heading level change resizes the gap above it.
        surface.applyPatch(
            BlockPatch([.insert(after: nil, blocks: [block("p0", "paragraph", "New first")])], origin: .localUser))
        assertStorageMatchesFresh("after inserting a first block")
        surface.applyPatch(
            BlockPatch([.props(blockID: "h2", props: heading("h2", level: 3, "Section").props)], origin: .localUser))
        assertStorageMatchesFresh("after changing a heading level")
    }

    /// A text edit can arrive with a settled block that is a placeholder or another type by now:
    /// no longer a list item, so the item above it needs the full gap back.
    func testTextEditWithAnotherSettledBlockRespacesItsNeighbour() {
        let items = [block("l1", "bulletListItem", "First"), block("l2", "bulletListItem", "Second")]
        var opaque = items[1]
        opaque.isOpaque = true
        XCTAssertTrue(AttributedDocumentProjection.isPlaceholder(opaque))
        for settled in [opaque, block("l2", "paragraph", "Second!")] {
            let surface = NativeTextSurface(blocks: items, storage: NativeTextView().textStorage, traits: largeTraits)
            surface.applyPatch(
                BlockPatch(
                    [.text(blockID: "l2", deltas: [TextDelta(range: 6..<6, replacement: "!")])], origin: .remote),
                settled: ["l2": settled])

            let fresh = AttributedDocumentProjection.attributedString(
                blocks: surface.blocks, traits: surface.traits, labels: surface.labels,
                geometry: surface.attachmentGeometry)
            XCTAssertTrue(surface.storage.isEqual(to: fresh), settled.node)
        }
    }

    // MARK: - Reading vs editing agreement

    /// Both surfaces compute the exact same outer gap for every pair of adjacent blocks and the
    /// same line-height multiple for every block kind.
    func testReadOnlyAndNativeEditorAgreeOnSpacingAndLineHeight() {
        let kinds: [(name: String, kind: BlockKind, snapshot: BlockSnapshot)] = [
            ("paragraph", .paragraph, block("p", "paragraph")),
            ("h1", .heading(level: 1), heading("h1", level: 1)),
            ("h2", .heading(level: 2), heading("h2", level: 2)),
            ("h3", .heading(level: 3), heading("h3", level: 3)),
            ("bullet", .bulletItem, block("b", "bulletListItem")),
            ("numbered", .numberedItem, block("n", "numberedListItem")),
            ("checklist", .checklistItem(checked: false), block("c", "checkListItem")),
            ("quote", .quote, block("q", "quote")),
            ("code", .codeBlock(language: "swift"), block("code", "codeBlock")),
        ]

        for entry in kinds {
            let readAppearance = blockTextAppearance(for: entry.kind, text: "Sample")
            let nativeMultiple = AttributedDocumentProjection.lineHeightMultiple(for: entry.snapshot)
            XCTAssertEqual(
                readAppearance.lineHeightMultiple, nativeMultiple,
                "\(entry.name): reading and editing disagree on lineHeightMultiple")
        }

        for prev in kinds {
            for curr in kinds {
                let readGap = EditorBlockMetrics.interBlockSpacing(from: prev.kind, to: curr.kind)
                let prevSpacing = AttributedDocumentProjection.blockVerticalSpacing(
                    for: prev.snapshot, previous: nil, next: curr.snapshot, traits: largeTraits)
                let currSpacing = AttributedDocumentProjection.blockVerticalSpacing(
                    for: curr.snapshot, previous: prev.snapshot, next: nil, traits: largeTraits)
                // Subtract inner chrome padding (quote/code) to compare outer inter-block gaps.
                let prevInnerAfter: CGFloat =
                    prev.snapshot.node == "quote"
                    ? EditorBlockMetrics.quoteVerticalPadding
                    : (prev.snapshot.node == "codeBlock" ? EditorBlockMetrics.decorationPadding : 0)
                let currInnerBefore: CGFloat =
                    curr.snapshot.node == "quote"
                    ? EditorBlockMetrics.quoteVerticalPadding
                    : (curr.snapshot.node == "codeBlock"
                        ? UIFontMetrics(forTextStyle: .body).scaledValue(
                            for: NativeBlockMetrics.codeHeaderHeight, compatibleWith: largeTraits)
                        : 0)
                let nativeGap = (prevSpacing.after - prevInnerAfter) + (currSpacing.before - currInnerBefore)
                XCTAssertEqual(
                    nativeGap, readGap, accuracy: 0.001,
                    "\(prev.name) -> \(curr.name): native gap \(nativeGap) != reading gap \(readGap)")
            }
        }
    }

    /// One patch can edit a block's first characters and change its neighbour: the whole block takes the
    /// new spacing, not only the edited characters.
    func testTextEditBesideANeighbourChangeRestylesTheWholeBlock() throws {
        let initial = [
            block("l1", "bulletListItem", "One"), block("l2", "bulletListItem", "Two"), block("p1", "paragraph"),
        ]
        let surface = NativeTextSurface(blocks: initial, storage: NativeTextView().textStorage, traits: largeTraits)
        surface.applyPatch(
            BlockPatch(
                [.remove(blockIDs: ["l2"]), .text(blockID: "l1", deltas: [TextDelta(range: 0..<3, replacement: "X")])],
                origin: .localUser))
        let range = try XCTUnwrap(surface.rangeIndex.entry(for: "l1")).range
        for offset in range.location..<NSMaxRange(range) {
            let style = surface.storage.attribute(.paragraphStyle, at: offset, effectiveRange: nil) as? NSParagraphStyle
            XCTAssertEqual(style?.paragraphSpacing, EditorBlockMetrics.blockSpacing, "offset \(offset)")
        }
    }

    /// The read-only page draws one-line rows at the token's line height too: no adornment stretches its row.
    func testReadOnlyRowsAreOneLineHigh() throws {
        let font = DocsDocumentFont.uiFont(DocsTypographySpec.body, compatibleWith: largeTraits)
        let expected =
            font.lineHeight + EditorBlockMetrics.leading(for: font, multiple: EditorBlockMetrics.bodyLineHeightMultiple)
        for kind: BlockKind in [.paragraph, .bulletItem, .numberedItem, .checklistItem(checked: false)] {
            let row = MarkdownBlockView(
                block: EditorBlock(kind: kind, text: "One line"), serverOrigin: "https://docs.llun.dev",
                isOffline: false
            )
            .environment(LocalizationStore())
            .environment(\.dynamicTypeSize, .large)
            let size = UIHostingController(rootView: row).sizeThatFits(in: CGSize(width: 390, height: 1_000))
            XCTAssertEqual(size.height, expected, accuracy: 0.5, "\(kind)")
        }
    }

    // MARK: - Caret, selection and hit-testing

    /// With the new line height, caret rects stay sane, hit-testing via
    /// `closestPosition(to:)` lands on the right characters across wrapped lines, and multi-line
    /// selections cover every selected line.
    func testCaretSelectionAndHitTestingLandOnRightCharacters() throws {
        let longText =
            "Reading rhythm gives longer prose lines room to breathe so the eye tracks cleanly from one line to the next."
        let blocks = [
            block("p1", "paragraph", longText),
            heading("h2", level: 2, "Section Heading"),
            block("l1", "bulletListItem", "First list item"),
            block("l2", "bulletListItem", "Second list item"),
        ]
        let view = NativeTextView()
        let surface = NativeTextSurface(blocks: blocks, storage: view.textStorage, traits: largeTraits)
        view.blockControls.surface = surface
        view.isEditable = true

        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 320, height: 640))
        window.addSubview(view)
        view.frame = window.bounds
        window.isHidden = false
        defer {
            view.removeFromSuperview()
            window.isHidden = true
        }
        view.layoutIfNeeded()
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()

        let p1Range = try XCTUnwrap(surface.rangeIndex.entry(for: "p1")).textRange
        let startPos = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: p1Range.location))
        let midOffset = p1Range.location + p1Range.length / 2
        let midPos = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: midOffset))
        let endPos = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: NSMaxRange(p1Range) - 1))

        let startCaret = view.caretRect(for: startPos)
        let midCaret = view.caretRect(for: midPos)
        let endCaret = view.caretRect(for: endPos)

        // Paragraph actually wraps onto multiple lines.
        XCTAssertGreaterThan(endCaret.minY, startCaret.minY, "body paragraph wraps across multiple lines")

        // Caret heights are sane (neither collapsed nor oversized).
        let bodyFont = DocsDocumentFont.uiFont(DocsTypographySpec.body, compatibleWith: largeTraits)
        let expectedLine =
            bodyFont.lineHeight
            + EditorBlockMetrics.leading(for: bodyFont, multiple: EditorBlockMetrics.bodyLineHeightMultiple)
        // The lines are drawn at the token's pitch, not only styled with it.
        let layout = try XCTUnwrap(view.textLayoutManager)
        let p1Location = try XCTUnwrap(
            layout.location(layout.documentRange.location, offsetBy: p1Range.location))
        let drawn = try XCTUnwrap(layout.textLayoutFragment(for: p1Location)).textLineFragments
        XCTAssertGreaterThan(drawn.count, 1)
        for (line, next) in zip(drawn, drawn.dropFirst()) {
            XCTAssertEqual(
                next.typographicBounds.minY - line.typographicBounds.minY, expectedLine, accuracy: 0.01, "line pitch")
        }
        for caret in [startCaret, midCaret, endCaret] {
            XCTAssertFalse(caret.isNull || caret.isInfinite)
            XCTAssertGreaterThanOrEqual(caret.height, bodyFont.pointSize)
            XCTAssertLessThanOrEqual(caret.height, expectedLine + 4)
        }

        // Hit-testing at the centre of each character's caret rect resolves back to that character
        // (within 1 UTF-16 unit at line/character edge boundaries).
        for id in ["p1", "h2", "l1", "l2"] {
            let range = try XCTUnwrap(surface.rangeIndex.entry(for: id)).textRange
            let probeOffsets = [range.location + 2, range.location + range.length / 2, NSMaxRange(range) - 2]
            for offset in probeOffsets {
                let pos = try XCTUnwrap(view.position(from: view.beginningOfDocument, offset: offset))
                let rect = view.caretRect(for: pos)
                let hit = try XCTUnwrap(view.closestPosition(to: CGPoint(x: rect.midX, y: rect.midY)))
                let hitOffset = view.offset(from: view.beginningOfDocument, to: hit)
                XCTAssertLessThanOrEqual(
                    abs(hitOffset - offset), 1,
                    "\(id) offset \(offset): hit-test landed at \(hitOffset)")
            }
        }

        // Multi-line selection covers at least two distinct line rects.
        let selectionRange = try XCTUnwrap(view.textRange(from: startPos, to: endPos))
        let rects = view.selectionRects(for: selectionRange).map(\.rect).filter { !$0.isEmpty && !$0.isNull }
        XCTAssertGreaterThanOrEqual(rects.count, 2, "multi-line selection spans multiple line rects")
    }
}

/// The rhythm through a live editor: what typing continues with, and tap areas on closer rows.
@MainActor
final class ReadingRhythmEditingTests: NativeEditingTestCase {
    private func item(_ node: String, _ id: String, _ text: String) -> BlockNoteBlock {
        let checked: [(key: String, value: YAnyValue)] = node == "checkListItem" ? [("checked", .bool(false))] : []
        return BlockNoteBlock(node: node, props: Self.paragraphProps + checked, runs: [InlineRun(text)], id: id)
    }

    /// A block that changes type under a still caret: the next typed text takes the new spacing.
    func testTypingTakesTheSpacingOfABlockRetypedUnderTheCaret() async throws {
        let harness = try await makeHarness([paragraph("a", "A"), heading("h", "Head"), paragraph("b", "B")])
        addTeardownBlock { await harness.close() }
        setSelection(harness, NSRange(location: try location(harness.session, "h", 0), length: 0))
        let before = try XCTUnwrap(harness.view.typingAttributes[.paragraphStyle] as? NSParagraphStyle)
        XCTAssertGreaterThan(before.paragraphSpacingBefore, 0)

        harness.view.deleteBackward()
        await harness.settle()

        XCTAssertEqual(try block(harness.session, "h").node, "paragraph")
        let typing = try XCTUnwrap(harness.view.typingAttributes[.paragraphStyle] as? NSParagraphStyle)
        XCTAssertEqual(typing.paragraphSpacingBefore, 0)
    }

    /// Toggles and checkboxes on neighbouring rows share the space between them.
    func testNeighbouringToggleAndCheckboxTargetsDoNotOverlap() async throws {
        let harness = try await makeHarness([
            item("toggleListItem", "t1", "One"), item("toggleListItem", "t2", "Two"),
            item("checkListItem", "c1", "Three"),
        ])
        addTeardownBlock { await harness.close() }
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 800))
        harness.view.frame = window.bounds
        window.addSubview(harness.view)
        window.isHidden = false
        harness.view.layoutIfNeeded()
        let controls = try XCTUnwrap(harness.view.blockControls)
        let frames = [
            try XCTUnwrap(controls.toggleButtons["t1"]).frame, try XCTUnwrap(controls.toggleButtons["t2"]).frame,
            try XCTUnwrap(controls.checkboxes["c1"]).frame,
        ]
        for (upper, lower) in zip(frames, frames.dropFirst()) {
            XCTAssertLessThanOrEqual(upper.maxY, lower.minY + 0.5)
            XCTAssertGreaterThan(lower.height, 24)
        }
    }
}
