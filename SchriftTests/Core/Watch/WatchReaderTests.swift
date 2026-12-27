import XCTest

@testable import SchriftCore

final class WatchReaderTests: XCTestCase {
    private let labels = WatchReaderLabels(
        image: "Image", attachment: "Attachment", checked: "Done", unchecked: "Not done",
        pending: "Pending", readOnlyHint: "Read-only. Open this page on your iPhone to change.")

    private func lines(_ markdown: String) -> [WatchReaderLine] {
        watchReaderLines(parseEditorBlocks(markdown), labels: labels)
    }

    func testHeadingsKeepTheirLevel() {
        let lines = lines("# One\n## Two\n### Three")
        XCTAssertEqual(lines.map(\.kind), [.heading(level: 1), .heading(level: 2), .heading(level: 3)])
        XCTAssertEqual(lines.map(\.text), ["One", "Two", "Three"])
    }

    func testBulletsGetABulletPrefix() {
        let lines = lines("- a\n- b")
        XCTAssertEqual(lines.map(\.kind), [.bullet, .bullet])
        XCTAssertEqual(lines.map(\.prefix), ["•", "•"])
    }

    func testNumberedItemsNumberFromOneAndRestartInANestedList() {
        let lines = lines("1. a\n2. b\n   1. c")
        XCTAssertEqual(lines.map(\.kind), [.numbered, .numbered, .numbered])
        XCTAssertEqual(lines.map(\.prefix), ["1.", "2.", "1."])
        XCTAssertEqual(lines.map(\.indent), [0, 0, 1])
    }

    func testChecklistCarriesItsTickedStateAndSpokenState() {
        let lines = lines("- [x] done\n- [ ] todo")
        XCTAssertEqual(lines.map(\.kind), [.checklist(checked: true), .checklist(checked: false)])
        XCTAssertEqual(lines[0].accessibilityLabel, "done, Done")
        XCTAssertEqual(lines[1].accessibilityLabel, "todo, Not done")
    }

    func testImageLineNamesItsAltText() {
        let lines = lines("![diagram](https://example.com/a.png)")
        XCTAssertEqual(lines.map(\.kind), [.media])
        XCTAssertEqual(lines.first?.text, "diagram")
    }

    func testUnnamedImageAndAttachmentFallBackToTheirLabels() {
        let blocks = [
            EditorBlock(kind: .image(alt: "", url: "https://example.com/a.png")),
            EditorBlock(kind: .attachment(name: " ", url: "https://example.com/f.pdf")),
        ]
        let lines = watchReaderLines(blocks, labels: labels)
        XCTAssertEqual(lines.map(\.text), ["Image", "Attachment"])
    }

    func testAttachmentLineNamesTheFile() {
        let lines = watchReaderLines(
            [EditorBlock(kind: .attachment(name: "Q3 report.pdf", url: "https://example.com/f.pdf"))],
            labels: labels)
        XCTAssertEqual(lines.map(\.kind), [.media])
        XCTAssertEqual(lines.first?.text, "Q3 report.pdf")
    }

    func testQuoteCodeDividerAndUnknownKeepTheirKinds() {
        let lines = lines("> quoted\n\n```\nlet x = 1\n```\n\n---\n\n<div>raw</div>")
        XCTAssertEqual(lines.map(\.kind), [.quote, .code, .divider, .unknown])
        XCTAssertEqual(lines[1].text, "let x = 1")
    }

    func testEmptyMarkdownHasNoLines() {
        XCTAssertTrue(lines("").isEmpty)
    }

    func testFooterNamesTheRelativeAge() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let syncedAt = now.addingTimeInterval(-300)
        let text = watchReaderSyncedText(
            syncedAt: syncedAt, now: now, locale: Locale(identifier: "en"),
            format: "Synced %@ from iPhone")
        XCTAssertEqual(text, "Synced 5m ago from iPhone")
    }

    func testChecklistVoiceOverLabelDropsInlineSyntax() {
        let lines = watchReaderLines(parseEditorBlocks("- [x] **Ship** the *release*"), labels: labels)
        XCTAssertEqual(lines.first?.accessibilityLabel, "Ship the release, \(labels.checked)")
    }

    func testParseCacheParsesOncePerMarkdownAndLanguageAndPreservesChecklistMetadata() {
        let cache = WatchReaderParseCache()
        let markdown = "# Title\n\n- [ ] **First** item\n- [x] *Second* item"

        let first = cache.document(markdown: markdown, language: .english, labels: labels)
        let second = cache.document(markdown: markdown, language: .english, labels: labels)

        XCTAssertEqual(cache.parseCount, 1, "repeated ticks with unchanged markdown and language reuse cached parse")
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.checklistItemCount, 2)
        XCTAssertEqual(first.lines.map(\.checklistOrdinal), [nil, 0, 1])
        XCTAssertEqual(first.lines[1].spokenText, "First item")
        XCTAssertEqual(first.lines[2].spokenText, "Second item")
        XCTAssertEqual(String(first.lines[1].attributedText.characters), "First item")

        let frenchLabels = WatchReaderLabels(
            image: "Image", attachment: "Pièce jointe", checked: "Fait", unchecked: "À faire")
        _ = cache.document(markdown: markdown, language: .french, labels: frenchLabels)
        XCTAssertEqual(cache.parseCount, 2, "changing language re-parses with the new labels")

        _ = cache.document(markdown: markdown + "\n- [ ] Third", language: .french, labels: frenchLabels)
        XCTAssertEqual(cache.parseCount, 3, "changing markdown re-parses")
    }

    func testChecklistPresentationDistinguishesTickableAndReadOnlyRows() {
        let tickableChecked = watchChecklistPresentation(
            text: "Buy milk", checked: true, canTick: true, isPending: false, labels: labels)
        let tickableUnchecked = watchChecklistPresentation(
            text: "Buy milk", checked: false, canTick: true, isPending: false, labels: labels)
        let tickablePending = watchChecklistPresentation(
            text: "Buy milk", checked: true, canTick: true, isPending: true, labels: labels)
        let readOnlyChecked = watchChecklistPresentation(
            text: "Buy milk", checked: true, canTick: false, isPending: false, labels: labels)
        let readOnlyUnchecked = watchChecklistPresentation(
            text: "Buy milk", checked: false, canTick: false, isPending: false, labels: labels)
        let readOnlyIgnoringPending = watchChecklistPresentation(
            text: "Buy milk", checked: false, canTick: false, isPending: true, labels: labels)

        XCTAssertTrue(tickableChecked.isInteractive)
        XCTAssertEqual(tickableChecked.checkboxStyle, .interactiveChecked)
        XCTAssertEqual(tickableChecked.accessibilityLabel, "Buy milk, Done")
        XCTAssertNil(tickableChecked.accessibilityHint)

        XCTAssertTrue(tickableUnchecked.isInteractive)
        XCTAssertEqual(tickableUnchecked.checkboxStyle, .interactiveUnchecked)
        XCTAssertEqual(tickableUnchecked.accessibilityLabel, "Buy milk, Not done")
        XCTAssertNil(tickableUnchecked.accessibilityHint)

        XCTAssertEqual(tickablePending.accessibilityLabel, "Buy milk, Done, Pending")
        XCTAssertNil(tickablePending.accessibilityHint)

        XCTAssertFalse(readOnlyChecked.isInteractive)
        XCTAssertEqual(readOnlyChecked.checkboxStyle, .readOnlyChecked)
        XCTAssertNotEqual(readOnlyChecked.checkboxStyle, tickableChecked.checkboxStyle)
        XCTAssertEqual(readOnlyChecked.accessibilityLabel, "Buy milk, Done")
        XCTAssertEqual(readOnlyChecked.accessibilityHint, labels.readOnlyHint)

        XCTAssertFalse(readOnlyUnchecked.isInteractive)
        XCTAssertEqual(readOnlyUnchecked.checkboxStyle, .readOnlyUnchecked)
        XCTAssertNotEqual(readOnlyUnchecked.checkboxStyle, tickableUnchecked.checkboxStyle)
        XCTAssertNotEqual(readOnlyChecked.checkboxStyle, readOnlyUnchecked.checkboxStyle)
        XCTAssertEqual(readOnlyUnchecked.accessibilityLabel, "Buy milk, Not done")
        XCTAssertEqual(readOnlyUnchecked.accessibilityHint, labels.readOnlyHint)

        XCTAssertEqual(readOnlyIgnoringPending, readOnlyUnchecked)
    }
}
