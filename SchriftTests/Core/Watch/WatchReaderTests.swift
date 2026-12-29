import XCTest

@testable import SchriftCore

final class WatchReaderTests: XCTestCase {
    private let labels = WatchReaderLabels(
        image: "Image", attachment: "Attachment", checked: "Done", unchecked: "Not done",
        pending: "Pending", readOnly: "Read-only")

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

    /// Each card as its title and its `label=value` fields.
    private func cards(_ markdown: String) -> [[String]] {
        lines(markdown).compactMap { line in
            guard case .tableRow(let fields) = line.kind else { return nil }
            return [line.text]
                + fields.map { field in
                    let label = field.label.map { String($0.characters) + "=" } ?? ""
                    return label + String(field.value.characters)
                }
        }
    }

    func testTableIsOneCardPerRowUnderItsColumnNames() {
        let table = """
            | City       | Day        | Cost       |
            | ---------- | :--------: | ---------- |
            | Berlin     | **Mon**    | €120       |
            | Prague     |            | a\\|b       |
            |            |            |            |
            """
        XCTAssertEqual(
            cards("Before\n\n\(table)\n\nAfter"), [["Berlin", "Day=Mon", "Cost=€120"], ["Prague", "Cost=a|b"]])
        XCTAssertEqual(lines("Before\n\n\(table)\n\nAfter").count, 4, "the text around a table stays")
        XCTAssertEqual(lines(table).first?.accessibilityLabel, "City: Berlin, Day: Mon, Cost: €120")
    }

    func testTableWithoutAHeaderHasNoColumnNames() {
        let table =
            "|            |            |\n| ---------- | ---------- |\n| Q1         | 10         |\n|            | 12         |"
        XCTAssertEqual(cards(table), [["Q1", "10"], ["", "12"]])
        XCTAssertEqual(lines(table).map(\.accessibilityLabel), ["Q1, 10", "12"])
    }

    func testTableCellKeepsItsLineBreak() {
        let table =
            "| A\\\nB        | C          |\n| ---------- | ---------- |\n| d\\\ne        | f\\\ng        |\n| h          | i          |"
        XCTAssertEqual(cards(table).map(\.count), [2, 2])
        XCTAssertEqual(cards(table).first?.last, "C=f\ng")
        XCTAssertEqual(lines(table).first?.accessibilityLabel, "A\nB: d\ne, C: f\ng")
    }

    func testTableCellMayEndInAPipeBeforeItsLineBreak() {
        XCTAssertEqual(cards("| A | B |\n| --- | --- |\n| x | a\\|\\\nb |"), [["x", "B=a|\nb"]])
    }

    func testTableWithOnlyAHeaderStillShowsItsWords() {
        XCTAssertEqual(cards("| Name | Role |\n| --- | --- |"), [["Name", "Role"]])
    }

    func testTextThatOnlyLooksLikeATableStaysAsItIs() {
        for text in [
            "a | b\nc | d", "| a | b |\n| --- |", "a\n| --- |\nb",
            "| a | b |\n| --- | --- |\n| 1 | 2 |\nafterwards", "| a | b |\n| --- | --- |\n| 1 | 2\nafterwards",
            "see \\\na | b\n--- | ---\n1 | 2", "| two lines\nof prose |\n| --- |\n| 1 |",
            "    | a | b |\n    | --- | --- |\n    | 1 | 2 |",
        ] {
            XCTAssertEqual(lines(text).map(\.kind), [.unknown], text)
            XCTAssertEqual(lines(text).map(\.text), [text])
        }
    }

    func testTableRowsMayLeaveOutTheOuterPipes() {
        XCTAssertEqual(cards("| a | b\n| --- | ---\n| 1 | 2"), [["1", "b=2"]])
        XCTAssertEqual(cards("a | b\n--- | ---\n1 | 2"), [["1", "b=2"]])
        XCTAssertEqual(cards("| a | b |\n| --- | --- |\n| 1 | 2\n3 | 4"), [["1", "b=2"], ["3", "b=4"]])
        XCTAssertEqual(cards("a | b\n--- | ---\n1 | 2\\\n3 | 4"), [["1", "b=2\\"], ["3", "b=4"]])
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
            image: "Image", attachment: "Pièce jointe", checked: "Fait", unchecked: "À faire",
            pending: "En attente", readOnly: "Lecture seule")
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

        XCTAssertEqual(tickableChecked.checkboxStyle, .interactiveChecked)
        XCTAssertEqual(tickableChecked.accessibilityLabel, "Buy milk, Done")

        XCTAssertEqual(tickableUnchecked.checkboxStyle, .interactiveUnchecked)
        XCTAssertEqual(tickableUnchecked.accessibilityLabel, "Buy milk, Not done")

        XCTAssertEqual(tickablePending.accessibilityLabel, "Buy milk, Done, Pending")

        XCTAssertEqual(readOnlyChecked.checkboxStyle, .readOnlyChecked)
        XCTAssertNotEqual(readOnlyChecked.checkboxStyle, tickableChecked.checkboxStyle)
        XCTAssertEqual(readOnlyChecked.accessibilityLabel, "Buy milk, Done, Read-only")

        XCTAssertEqual(readOnlyUnchecked.checkboxStyle, .readOnlyUnchecked)
        XCTAssertNotEqual(readOnlyUnchecked.checkboxStyle, tickableUnchecked.checkboxStyle)
        XCTAssertNotEqual(readOnlyChecked.checkboxStyle, readOnlyUnchecked.checkboxStyle)
        XCTAssertEqual(readOnlyUnchecked.accessibilityLabel, "Buy milk, Not done, Read-only")

        XCTAssertEqual(readOnlyIgnoringPending, readOnlyUnchecked)
    }
}
