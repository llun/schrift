import SwiftUI
import UIKit
import XCTest

@testable import Schrift

/// The design rests on one claim: markdown syntax can be drawn at **zero width**
/// while its characters stay in the text storage. That is what keeps every
/// `NSRange` in the editor a source offset and spares the caret subsystem an
/// offset map — and what keeps the full-overwrite save re-parsing exactly the
/// characters the user is looking at.
///
/// If these ever fail, the fix is not to relax them: it is to fall back to
/// drawing the syntax dimmed but visible.
@MainActor
final class BlockTextRenderingTests: XCTestCase {

    private func makeView(_ text: String, kind: BlockKind = .paragraph) -> EditorUITextView {
        let view = EditorUITextView.textKit1()
        view.frame = CGRect(x: 0, y: 0, width: 2000, height: 1000)
        view.isScrollEnabled = false
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        // Pin the container so `usedRect` measures the text, not the layout pass.
        view.textContainer.widthTracksTextView = false
        view.textContainer.size = CGSize(width: 2000, height: CGFloat.greatestFiniteMagnitude)
        view.text = text
        restyle(view, kind: kind)
        return view
    }

    private func restyle(_ view: EditorUITextView, kind: BlockKind) {
        view.applyInlineStyling(blockTextStyling(for: EditorBlock(kind: kind, text: view.text ?? "")))
    }

    private func renderedWidth(_ view: EditorUITextView) -> CGFloat {
        view.layoutManager.ensureLayout(for: view.textContainer)
        return view.layoutManager.usedRect(for: view.textContainer).width
    }

    private func rgba(_ color: UIColor?) -> [CGFloat]? {
        guard
            let components = color?.cgColor.converted(
                to: CGColorSpace(name: CGColorSpace.sRGB)!, intent: .defaultIntent, options: nil)?.components
        else { return nil }
        return components.map { ($0 * 255).rounded() }
    }

    // MARK: - The load-bearing claim

    /// A link renders exactly as wide as its label alone: the `[`, `](` , url and
    /// `)` contribute nothing at all.
    func testLinkSyntaxIsDrawnAtZeroWidth() {
        let styled = makeView("See [Review](https://x.dev/) now")
        let plain = makeView("See Review now")
        XCTAssertEqual(renderedWidth(styled), renderedWidth(plain), accuracy: 0.5)
    }

    /// Strikethrough keeps the base font, so its delimiters are the clean case
    /// for measuring: `~~` must add no advance whatsoever.
    func testEmphasisDelimitersAreDrawnAtZeroWidth() {
        let styled = makeView("a ~~b~~ c")
        let plain = makeView("a b c")
        XCTAssertEqual(renderedWidth(styled), renderedWidth(plain), accuracy: 0.5)
    }

    /// Escaped delimiters are *not* syntax for the mark — the backslash is, and
    /// the `~` it escapes stays visible. Guards against hiding too much.
    func testEscapedDelimitersStayVisibleAndOnlyTheBackslashIsHidden() {
        let styled = makeView("a \\~b\\~ c")
        let plain = makeView("a ~b~ c")
        XCTAssertEqual(renderedWidth(styled), renderedWidth(plain), accuracy: 0.5)
    }

    func testTheBufferKeepsEveryCharacterThatWasHidden() {
        let source = "See [Review](https://x.dev/) now"
        let view = makeView(source)
        XCTAssertEqual(view.text, source)
        XCTAssertEqual(view.textStorage.length, (source as NSString).length)
        // Glyph indexes survive too — the characters are laid out, just not drawn.
        XCTAssertEqual(view.layoutManager.numberOfGlyphs, (source as NSString).length)
    }

    func testHiddenRangesAndLinksComeFromTheScanner() {
        let source = "See [Review](https://x.dev/) now"
        let view = makeView(source)
        XCTAssertEqual(view.hiddenRanges, InlineMarkdown.layout(of: source).syntax)
        XCTAssertEqual(view.linkSpans.map(\.label), ["Review"])
        XCTAssertEqual(view.linkSpans.map(\.url), ["https://x.dev/"])
    }

    // MARK: - Blocks whose text is literal

    func testACodeBlockHidesNothingAndStylesNothing() {
        let view = makeView("let x = **not bold** // [a](b)", kind: .codeBlock(language: "swift"))
        XCTAssertEqual(view.hiddenRanges, [])
        XCTAssertEqual(view.linkSpans, [])
        XCTAssertNil(view.textStorage.attribute(.underlineStyle, at: 24, effectiveRange: nil))
    }

    func testAnUnknownBlockHidesNothing() {
        let view = makeView("| a | [b](c) |", kind: .unknown)
        XCTAssertEqual(view.hiddenRanges, [])
        XCTAssertEqual(view.linkSpans, [])
    }

    // MARK: - Attributes

    func testTheLinkLabelIsPaintedWithTheBrandColor() {
        let view = makeView("See [Review](https://x.dev/) now")
        // Index 5 is the "R" of "Review"; index 4 is the hidden "[".
        let color = view.textStorage.attribute(.foregroundColor, at: 5, effectiveRange: nil) as? UIColor
        XCTAssertEqual(rgba(color), rgba(UIColor(Color(hex: DocsColorHex.textBrand))))
        let underline = view.textStorage.attribute(.underlineStyle, at: 5, effectiveRange: nil) as? Int
        XCTAssertEqual(underline, NSUnderlineStyle.single.rawValue)
    }

    func testTextOutsideALinkKeepsTheBlockColor() {
        let view = makeView("See [Review](https://x.dev/) now")
        let color = view.textStorage.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? UIColor
        XCTAssertEqual(rgba(color), rgba(UIColor(DocsColor.textPrimary)))
        XCTAssertNil(view.textStorage.attribute(.underlineStyle, at: 0, effectiveRange: nil))
    }

    func testBoldInsideAHeadingStaysHeadingSized() throws {
        let view = makeView("A **big** title", kind: .heading(level: 1))
        let font = try XCTUnwrap(view.textStorage.attribute(.font, at: 4, effectiveRange: nil) as? UIFont)
        // Compared against the block's own resolved font, not a literal: heading
        // fonts scale with Dynamic Type, and what this pins is that the bold run
        // keeps the heading's size rather than dropping to body.
        XCTAssertEqual(
            font.pointSize, blockTextStyling(for: EditorBlock(kind: .heading(level: 1), text: "")).font.pointSize)
        XCTAssertGreaterThan(
            font.pointSize, blockTextStyling(for: EditorBlock(kind: .paragraph, text: "")).font.pointSize)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitBold))
    }

    func testInlineCodeTakesTheMonospacedFace() throws {
        let view = makeView("a `b` c")
        let font = try XCTUnwrap(view.textStorage.attribute(.font, at: 3, effectiveRange: nil) as? UIFont)
        XCTAssertTrue(font.fontDescriptor.symbolicTraits.contains(.traitMonoSpace))
    }

    func testStrikethroughIsApplied() {
        let view = makeView("a ~~b~~ c")
        let value = view.textStorage.attribute(.strikethroughStyle, at: 4, effectiveRange: nil) as? Int
        XCTAssertEqual(value, NSUnderlineStyle.single.rawValue)
    }

    // MARK: - Backspace over hidden characters

    func testBackspaceAfterALinkDeletesTheLabelsLastLetter() {
        let view = makeView("[Review](https://x.dev/)")
        view.selectedRange = NSRange(location: view.textStorage.length, length: 0)
        view.deleteBackward()
        XCTAssertEqual(view.text, "[Revie](https://x.dev/)")
    }

    func testBackspaceInsideALabelIsOrdinary() {
        let view = makeView("[Review](https://x.dev/)")
        view.selectedRange = NSRange(location: 4, length: 0)  // after "Rev"
        view.deleteBackward()
        XCTAssertEqual(view.text, "[Reiew](https://x.dev/)")
    }

    /// Emptying a label stops it parsing as a link and reveals its syntax rather
    /// than destroying anything. The buffer is always exactly the saved markdown.
    func testReducingALabelToNothingRevealsTheSyntaxInsteadOfLosingContent() {
        let view = makeView("[R](https://x.dev/)")
        view.selectedRange = NSRange(location: 2, length: 0)
        view.deleteBackward()
        XCTAssertEqual(view.text, "[](https://x.dev/)")
        restyle(view, kind: .paragraph)
        XCTAssertEqual(view.hiddenRanges, [], "an unparseable link must show its own syntax")
    }

    // MARK: - Selection

    /// Every offset `snappedSelection` yields is a hidden-run boundary or was
    /// never interior — so a caret dropped anywhere inside the url comes back out.
    func testTheCaretNeverRestsStrictlyInsideHiddenSyntax() {
        let view = makeView("See [Review](https://x.dev/) now")
        let length = view.textStorage.length
        for offset in 0...length {
            let snapped = snappedSelection(NSRange(location: offset, length: 0), hidden: view.hiddenRanges)
            let interior = view.hiddenRanges.contains { range in
                snapped.location > range.location && snapped.location < range.location + range.length
            }
            XCTAssertFalse(interior, "caret \(offset) snapped to \(snapped.location), which is hidden")
        }
    }

    // MARK: - Tap hit-testing

    /// The point at the centre of the link's rendered label.
    private func labelCentre(_ view: EditorUITextView, labelRange: NSRange) -> CGPoint {
        view.layoutManager.ensureLayout(for: view.textContainer)
        let glyphRange = view.layoutManager.glyphRange(forCharacterRange: labelRange, actualCharacterRange: nil)
        let rect = view.layoutManager.boundingRect(forGlyphRange: glyphRange, in: view.textContainer)
        return CGPoint(x: rect.midX, y: rect.midY)
    }

    func testTappingTheLabelFindsTheLink() throws {
        let view = makeView("See [Review](https://x.dev/) now")
        let span = try XCTUnwrap(view.linkSpans.first)
        XCTAssertEqual(view.linkSpan(at: labelCentre(view, labelRange: span.labelRange))?.url, "https://x.dev/")
    }

    /// The syntax is zero-width, so it sits on the same pixels as the text next
    /// to it. Hit-testing the link's *full* range would open the menu when the
    /// user taps the space after it.
    func testTappingBesideTheLabelFindsNothing() throws {
        let view = makeView("See [Review](https://x.dev/) now")
        let span = try XCTUnwrap(view.linkSpans.first)
        let centre = labelCentre(view, labelRange: span.labelRange)

        // The word "See", well before the label.
        XCTAssertNil(view.linkSpan(at: CGPoint(x: 2, y: centre.y)))
        // Far to the right of all the text.
        XCTAssertNil(view.linkSpan(at: CGPoint(x: 1500, y: centre.y)))
    }

    func testTappingABlockWithNoLinksFindsNothing() {
        let view = makeView("Just some prose.")
        XCTAssertNil(view.linkSpan(at: CGPoint(x: 10, y: 5)))
    }

    func testTheSecondOfTwoLinksIsFoundByItsOwnLabel() throws {
        let view = makeView("[one](https://a.dev/) and [two](https://b.dev/)")
        XCTAssertEqual(view.linkSpans.count, 2)
        let second = view.linkSpans[1]
        XCTAssertEqual(view.linkSpan(at: labelCentre(view, labelRange: second.labelRange))?.url, "https://b.dev/")
    }

    // MARK: - Page chips

    private let chipHost = "docs.example.org"
    private let page = "https://docs.example.org/docs/11111111-1111-4111-8111-111111111111/"

    /// The same view as `makeView`, styled with the server host so document links
    /// become page chips — as the editing row styles it.
    private func makeChipView(_ text: String, serverHost: String) -> EditorUITextView {
        let view = makeView(text)
        view.applyInlineStyling(
            blockTextStyling(for: EditorBlock(kind: .paragraph, text: text), serverHost: serverHost))
        return view
    }

    /// The chip is display only: not one character enters the buffer, and every
    /// glyph still maps to its source character — so every `NSRange` is still a
    /// source offset and the save re-parses exactly what was loaded.
    func testADocumentLinkChipLeavesTheBufferByteIdentical() {
        let source = "See [Roadmap](\(page)) now"
        let view = makeChipView(source, serverHost: chipHost)
        XCTAssertEqual(view.text, source)
        XCTAssertEqual(view.textStorage.length, (source as NSString).length)
        XCTAssertEqual(view.layoutManager.numberOfGlyphs, (source as NSString).length)
        XCTAssertEqual(view.hiddenRanges, InlineMarkdown.layout(of: source).syntax)
        XCTAssertEqual(
            view.documentLinkChips,
            [DocumentLinkChipSpan(slotIndex: 4, labelRange: NSRange(location: 5, length: 7))])
    }

    /// The hidden `[` becomes the icon's slot: the chip renders exactly the title
    /// plus `slotWidth` — the same whole points the reading surface's inline icon
    /// adds, which is what keeps a line wrapping at the same word on both.
    func testADocumentLinkChipAddsExactlyTheIconSlotWidth() {
        let chip = makeChipView("See [Roadmap](\(page)) now", serverHost: chipHost)
        let plain = makeView("See Roadmap now")
        let slot = DocumentLinkChipMetrics(
            fontSize: blockTextStyling(for: EditorBlock(kind: .paragraph, text: "")).font.pointSize
        ).slotWidth
        XCTAssertGreaterThan(slot, 0)
        XCTAssertEqual(renderedWidth(chip), renderedWidth(plain) + slot, accuracy: 0.5)
    }

    /// Negative control for the width claim: without a server host the same
    /// link is an ordinary one, drawn at its title's width with its syntax at zero.
    func testWithoutAServerHostADocumentLinkIsAnOrdinaryLink() {
        let view = makeChipView("See [Roadmap](\(page)) now", serverHost: "")
        XCTAssertEqual(view.documentLinkChips, [])
        XCTAssertEqual(renderedWidth(view), renderedWidth(makeView("See Roadmap now")), accuracy: 0.5)
        let underline = view.textStorage.attribute(.underlineStyle, at: 5, effectiveRange: nil) as? Int
        XCTAssertEqual(underline, NSUnderlineStyle.single.rawValue)
    }

    /// A chip's title takes the brand ink but no underline; an external link in
    /// the same block keeps its underline and gets no slot.
    func testADocumentLinkTitleIsNotUnderlinedWhileAnExternalLinkIs() {
        let source = "[Roadmap](\(page)) or [site](https://x.dev/)"
        let view = makeChipView(source, serverHost: chipHost)
        XCTAssertEqual(view.documentLinkChips.map(\.slotIndex), [0])
        // Index 1 is the "R" of "Roadmap".
        XCTAssertNil(view.textStorage.attribute(.underlineStyle, at: 1, effectiveRange: nil))
        let color = view.textStorage.attribute(.foregroundColor, at: 1, effectiveRange: nil) as? UIColor
        XCTAssertEqual(rgba(color), rgba(UIColor(Color(hex: DocsColorHex.textBrand))))
        let siteLabel = (source as NSString).range(of: "site").location
        let underline = view.textStorage.attribute(.underlineStyle, at: siteLabel, effectiveRange: nil) as? Int
        XCTAssertEqual(underline, NSUnderlineStyle.single.rawValue)
    }

    /// Restyling to a block that renders no inline markdown drops the chips, or
    /// a code block's literal `[` would be laid out as an icon slot.
    func testConvertingToACodeBlockClearsTheChips() {
        let source = "See [Roadmap](\(page)) now"
        let view = makeChipView(source, serverHost: chipHost)
        XCTAssertFalse(view.documentLinkChips.isEmpty)
        view.applyInlineStyling(
            blockTextStyling(for: EditorBlock(kind: .codeBlock(language: ""), text: source), serverHost: chipHost))
        XCTAssertEqual(view.documentLinkChips, [])
        XCTAssertEqual(
            renderedWidth(view), renderedWidth(makeView(source, kind: .codeBlock(language: ""))), accuracy: 0.5)
    }

    /// The horizontal advance of a chip's slot glyph: from the `[` to the first
    /// character of the title, which is where the reading surface's icon sits.
    private func slotAdvance(_ view: EditorUITextView, chip: DocumentLinkChipSpan) -> CGFloat {
        let manager = view.layoutManager
        manager.ensureLayout(for: view.textContainer)
        let slot = manager.glyphIndexForCharacter(at: chip.slotIndex)
        let title = manager.glyphIndexForCharacter(at: chip.labelRange.location)
        return manager.location(forGlyphAt: title).x - manager.location(forGlyphAt: slot).x
    }

    /// Puts the view in a windowed scene as first responder, so UIKit accepts
    /// the input method's `setMarkedText` the way it does from a keyboard. The
    /// caller passes the result to `endComposing` in a `defer`.
    private func makeComposing(_ view: EditorUITextView) throws -> (window: UIWindow, previousKeyWindow: UIWindow?) {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 2000, height: 1000)
        window.addSubview(view)
        window.makeKeyAndVisible()
        XCTAssertTrue(view.becomeFirstResponder())
        return (window, previousKeyWindow)
    }

    private func endComposing(_ session: (window: UIWindow, previousKeyWindow: UIWindow?)) {
        session.window.endEditing(true)
        session.window.isHidden = true
        session.previousKeyWindow?.makeKey()
    }

    /// Composing with an IME *after* a chip leaves the chip alone: each keystroke
    /// restyles, and dropping the slot there would re-wrap the line under the
    /// caret on every character of a CJK composition.
    func testMarkedTextAfterAChipKeepsItsSlot() throws {
        let source = "See [Roadmap](\(page)) now"
        let styling = blockTextStyling(for: EditorBlock(kind: .paragraph, text: source), serverHost: chipHost)
        let view = makeChipView(source, serverHost: chipHost)
        let session = try makeComposing(view)
        defer { endComposing(session) }
        let chip = DocumentLinkChipSpan(slotIndex: 4, labelRange: NSRange(location: 5, length: 7))
        let slot = DocumentLinkChipMetrics(fontSize: styling.font.pointSize).slotWidth
        XCTAssertEqual(slotAdvance(view, chip: chip), slot, accuracy: 0.5)

        view.selectedRange = NSRange(location: (source as NSString).length, length: 0)
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        _ = try XCTUnwrap(view.markedTextRange)
        view.applyInlineStyling(styling)
        view.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0))
        view.applyInlineStyling(styling)

        XCTAssertNotNil(view.markedTextRange, "restyling must not end the composition")
        XCTAssertEqual(view.text, source + "日本")
        XCTAssertEqual(view.documentLinkChips, [chip])
        XCTAssertEqual(slotAdvance(view, chip: chip), slot, accuracy: 0.5)
    }

    /// Composing *before* a chip moves it by the marked length on every
    /// keystroke, and it keeps its slot at each shifted index. Its new index is
    /// neither a previous slot nor inside the pre-composition hidden syntax, so a
    /// keep-rule keyed on either dropped every trailing chip on each keystroke.
    func testMarkedTextBeforeAChipKeepsItsSlotAtTheShiftedIndex() throws {
        let source = "See [Roadmap](\(page)) now"
        let styling = blockTextStyling(for: EditorBlock(kind: .paragraph, text: source), serverHost: chipHost)
        let view = makeChipView(source, serverHost: chipHost)
        let session = try makeComposing(view)
        defer { endComposing(session) }
        let chip = DocumentLinkChipSpan(slotIndex: 4, labelRange: NSRange(location: 5, length: 7))
        XCTAssertEqual(view.documentLinkChips, [chip])
        let slot = DocumentLinkChipMetrics(fontSize: styling.font.pointSize).slotWidth

        view.selectedRange = NSRange(location: 0, length: 0)
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        _ = try XCTUnwrap(view.markedTextRange)
        view.applyInlineStyling(styling)
        let afterOne = DocumentLinkChipSpan(slotIndex: 5, labelRange: NSRange(location: 6, length: 7))
        XCTAssertEqual(view.documentLinkChips, [afterOne])

        view.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0))
        view.applyInlineStyling(styling)

        XCTAssertNotNil(view.markedTextRange, "restyling must not end the composition")
        XCTAssertEqual(view.text, "日本" + source)
        let shifted = DocumentLinkChipSpan(slotIndex: 6, labelRange: NSRange(location: 7, length: 7))
        XCTAssertEqual(view.documentLinkChips, [shifted])
        XCTAssertEqual(slotAdvance(view, chip: shifted), slot, accuracy: 0.5)
        // The syntax after the marked text is recomputed too: the chip's
        // `](url)` stays hidden at its shifted index.
        let closing = view.layoutManager.glyphIndexForCharacter(at: NSMaxRange(shifted.labelRange))
        XCTAssertTrue(view.layoutManager.propertyForGlyph(at: closing).contains(.null))
    }

    /// Composing *inside* a chip's title drops that chip only; a chip after the
    /// marked text keeps its slot at its shifted index.
    func testMarkedTextInsideAChipDropsOnlyThatChip() throws {
        let source = "[Roadmap](\(page)) and [Plan](\(page))"
        let styling = blockTextStyling(for: EditorBlock(kind: .paragraph, text: source), serverHost: chipHost)
        let view = makeChipView(source, serverHost: chipHost)
        let session = try makeComposing(view)
        defer { endComposing(session) }
        XCTAssertEqual(view.documentLinkChips.count, 2)
        let second = try XCTUnwrap(view.documentLinkChips.last)

        // Inside "Roadmap", after "Ro".
        view.selectedRange = NSRange(location: 3, length: 0)
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        _ = try XCTUnwrap(view.markedTextRange)
        view.applyInlineStyling(styling)

        let shifted = DocumentLinkChipSpan(
            slotIndex: second.slotIndex + 1,
            labelRange: NSRange(location: second.labelRange.location + 1, length: second.labelRange.length))
        XCTAssertEqual(view.documentLinkChips, [shifted])
        XCTAssertEqual(
            slotAdvance(view, chip: shifted), DocumentLinkChipMetrics(fontSize: styling.font.pointSize).slotWidth,
            accuracy: 0.5)
    }

    /// A block whose only chip is dropped for the composition must keep
    /// recomputing its hidden syntax, or the stale `](url)` range swallows
    /// the second composed character.
    func testComposingInALoneChipsTitleNeverHidesAComposedCharacter() throws {
        let source = "[Roadmap](\(page))"
        let styling = blockTextStyling(for: EditorBlock(kind: .paragraph, text: source), serverHost: chipHost)
        let view = makeChipView(source, serverHost: chipHost)
        let session = try makeComposing(view)
        defer { endComposing(session) }
        XCTAssertEqual(view.documentLinkChips.count, 1)

        // At the end of "Roadmap", just before "]".
        view.selectedRange = NSRange(location: 8, length: 0)
        view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        _ = try XCTUnwrap(view.markedTextRange)
        view.applyInlineStyling(styling)
        view.setMarkedText("にほ", selectedRange: NSRange(location: 2, length: 0))
        _ = try XCTUnwrap(view.markedTextRange)
        view.applyInlineStyling(styling)

        XCTAssertEqual(view.documentLinkChips, [])
        let manager = view.layoutManager
        for index in 8..<10 {
            let glyph = manager.glyphIndexForCharacter(at: index)
            XCTAssertFalse(manager.propertyForGlyph(at: glyph).contains(.null), "character \(index) is hidden")
        }
    }

    // MARK: - Blocks that style nothing keep nothing stale

    /// Converting a block that held a link into a code block must drop its hidden
    /// ranges, or the syntax stays invisible in a block that renders verbatim.
    func testConvertingToACodeBlockClearsTheHiddenRanges() {
        let view = makeView("See [Review](https://x.dev/) now")
        XCTAssertFalse(view.hiddenRanges.isEmpty)
        restyle(view, kind: .codeBlock(language: ""))
        XCTAssertEqual(view.hiddenRanges, [])
        XCTAssertEqual(view.linkSpans, [])
    }

    // MARK: - Which links the editing surface chips

    func testOnlyDocumentLinksBecomeChipsAndTheSlotIsTheHiddenBracket() {
        let source = "[Roadmap](\(page)) and [site](https://example.com/)"
        let spans = documentLinkChipSpans(in: InlineMarkdown.layout(of: source), serverHost: chipHost)
        XCTAssertEqual(spans, [DocumentLinkChipSpan(slotIndex: 0, labelRange: NSRange(location: 1, length: 7))])
    }

    func testAnEmptyServerHostChipsNothing() {
        let source = "[Roadmap](\(page))"
        XCTAssertEqual(documentLinkChipSpans(in: InlineMarkdown.layout(of: source), serverHost: ""), [])
    }

    func testANestedMarkStillFindsTheBracketInsideItsHiddenRun() {
        // `**[` is one hidden run; the slot is still the `[` within it.
        let source = "**[Roadmap](\(page))**"
        let spans = documentLinkChipSpans(in: InlineMarkdown.layout(of: source), serverHost: chipHost)
        XCTAssertEqual(spans.map(\.slotIndex), [2])
    }
}
