import XCTest

@testable import Schrift
@testable import SchriftCore

/// The pure rules behind the "In this document" sheet: what an outline lists, what find matches,
/// which section a match counts toward, and how previous/next wrap.
final class DocumentOutlineTests: XCTestCase {
    private func heading(_ level: Int, _ text: String) -> EditorBlock {
        EditorBlock(kind: .heading(level: level), text: text)
    }

    private func paragraph(_ text: String) -> EditorBlock {
        EditorBlock(kind: .paragraph, text: text)
    }

    // MARK: - Plain text

    func testPlainTextStripsInlineMarkdownAndLinkTargets() {
        let block = paragraph("A **bold** move, see [the *plan*](https://example.org/x) and `code`.")

        XCTAssertEqual(outlinePlainText(of: block), "A bold move, see the plan and code.")
    }

    func testPlainTextUnescapesBackslashEscapes() {
        XCTAssertEqual(outlinePlainText(of: paragraph("2 \\* 3")), "2 * 3")
    }

    func testCodeAndUnknownBlocksAreTakenVerbatim() {
        let code = EditorBlock(kind: .codeBlock(language: "swift"), text: "let **x** = 1")
        let unknown = EditorBlock(kind: .unknown, text: "| a | **b** |")

        XCTAssertEqual(outlinePlainText(of: code), "let **x** = 1")
        XCTAssertEqual(outlinePlainText(of: unknown), "| a | **b** |")
    }

    func testAttachmentShowsItsNameAndPhotoAndDividerShowNothing() {
        let attachment = EditorBlock(
            kind: .attachment(name: "Budget.pdf", url: "https://docs.example.org/media/1/budget.pdf"))
        let image = EditorBlock(kind: .image(alt: "chart", url: "https://docs.example.org/media/1/chart.png"))
        let divider = EditorBlock(kind: .divider)

        XCTAssertEqual(outlinePlainText(of: attachment), "Budget.pdf")
        XCTAssertEqual(outlinePlainText(of: image), "")
        XCTAssertEqual(outlinePlainText(of: divider), "")
    }

    // MARK: - Find

    func testFindReturnsEveryOccurrenceInDocumentOrder() {
        let a = paragraph("The budget is tight")
        let b = paragraph("Nothing here")
        let c = heading(2, "Budget")
        let d = EditorBlock(kind: .bulletItem, text: "Trim the BUDGET")

        XCTAssertEqual(
            findMatches(in: [a, b, c, d], query: "budget"),
            [
                FindMatch(blockID: a.id, range: 4..<10),
                FindMatch(blockID: c.id, range: 0..<6),
                FindMatch(blockID: d.id, range: 9..<15),
            ])
    }

    func testThreeUsesInOneParagraphCountThreeAndStepInOrder() throws {
        let block = paragraph("alpha one alpha two alpha")
        let matches = findMatches(in: [block], query: "alpha")

        XCTAssertEqual(
            matches,
            [
                FindMatch(blockID: block.id, range: 0..<5),
                FindMatch(blockID: block.id, range: 10..<15),
                FindMatch(blockID: block.id, range: 20..<25),
            ])
        var index: Int?
        var visited: [Range<Int>] = []
        for _ in 0..<4 {
            let next = try XCTUnwrap(steppedMatchIndex(from: index, by: 1, count: matches.count))
            index = next
            visited.append(matches[next].range)
        }
        XCTAssertEqual(visited, [0..<5, 10..<15, 20..<25, 0..<5])
    }

    func testCodeBlockCountsEveryOccurrence() {
        let code = EditorBlock(kind: .codeBlock(language: "swift"), text: "let foo = foo + foo")

        XCTAssertEqual(
            findMatches(in: [code], query: "foo"),
            [
                FindMatch(blockID: code.id, range: 4..<7),
                FindMatch(blockID: code.id, range: 10..<13),
                FindMatch(blockID: code.id, range: 16..<19),
            ])
    }

    func testCardBlockStaysOneMatch() {
        let table = EditorBlock(kind: .unknown, text: "alpha\nalpha\nalpha")
        let attachment = EditorBlock(
            kind: .attachment(name: "alpha alpha.pdf", url: "https://docs.example.org/media/1/a.pdf"))
        let prose = paragraph("alpha alpha")

        let matches = findMatches(in: [table, attachment, prose], query: "alpha", cardBlockIDs: [table.id])

        XCTAssertEqual(
            matches,
            [
                FindMatch(blockID: table.id, range: 0..<5),
                FindMatch(blockID: attachment.id, range: 0..<5),
                FindMatch(blockID: prose.id, range: 0..<5),
                FindMatch(blockID: prose.id, range: 6..<11),
            ])
    }

    func testOverlappingOccurrencesAreNonOverlapping() {
        let triple = paragraph("aaa")
        let quad = paragraph("aaaa")

        XCTAssertEqual(findMatches(in: [triple], query: "aa"), [FindMatch(blockID: triple.id, range: 0..<2)])
        XCTAssertEqual(
            findMatches(in: [quad], query: "aa"),
            [FindMatch(blockID: quad.id, range: 0..<2), FindMatch(blockID: quad.id, range: 2..<4)])
    }

    func testFindUsesUTF16OffsetsAndGuardsAgainstZeroLengthMatches() {
        let emoji = paragraph("😀 alpha alpha")

        XCTAssertEqual(
            findMatches(in: [emoji], query: "alpha"),
            [FindMatch(blockID: emoji.id, range: 3..<8), FindMatch(blockID: emoji.id, range: 9..<14)])
        // Standalone combining diacritic under `.diacriticInsensitive` must not loop or emit empty ranges.
        XCTAssertEqual(findMatchRanges(in: "hello", query: "\u{0301}"), [])
    }

    func testFindIgnoresCaseAndDiacritics() {
        let cafe = paragraph("Meet at the Café")
        let school = paragraph("ÉCOLE du soir")

        XCTAssertEqual(findMatches(in: [cafe, school], query: "cafe").map(\.blockID), [cafe.id])
        XCTAssertEqual(findMatches(in: [cafe, school], query: "écOLE").map(\.blockID), [school.id])
        XCTAssertEqual(findMatches(in: [cafe, school], query: "CAFÉ").map(\.blockID), [cafe.id])
    }

    func testFindMatchesWhatTheReaderSeesNotTheMarkdown() {
        let marked = paragraph("a **bud**get line")
        let link = paragraph("[Roadmap](https://example.org/budget)")

        // The markers are not text anyone reads (`bud**get` reads "budget"), and a link's URL is not shown.
        XCTAssertEqual(findMatches(in: [marked, link], query: "budget"), [FindMatch(blockID: marked.id, range: 2..<8)])
        XCTAssertEqual(findMatches(in: [marked, link], query: "roadmap"), [FindMatch(blockID: link.id, range: 0..<7)])
        XCTAssertEqual(findMatches(in: [marked, link], query: "**"), [])
    }

    func testBlankQueryFindsNothing() {
        let blocks = [paragraph("anything"), paragraph("")]

        XCTAssertEqual(findMatches(in: blocks, query: ""), [])
        XCTAssertEqual(findMatches(in: blocks, query: "   "), [])
    }

    func testQueryIsTrimmed() {
        let block = paragraph("flights and hotels")

        XCTAssertEqual(findMatches(in: [block], query: "  hotels \n"), [FindMatch(blockID: block.id, range: 12..<18)])
    }

    // MARK: - Outline

    func testOutlineListsHeadingsOneToThreeWithTheirLevels() {
        let h1 = heading(1, "Trip")
        let h2 = heading(2, "Budget")
        let h3 = heading(3, "Hotels")
        let outline = buildOutline(blocks: [
            h1, paragraph("intro"), h2, h3, heading(4, "Too deep"), heading(6, "Deeper"),
        ])

        XCTAssertEqual(
            outline,
            [
                OutlineItem(level: 1, title: "Trip", blockID: h1.id, matchCount: 0),
                OutlineItem(level: 2, title: "Budget", blockID: h2.id, matchCount: 0),
                OutlineItem(level: 3, title: "Hotels", blockID: h3.id, matchCount: 0),
            ])
    }

    func testOutlineTitleIsThePlainTextOfTheHeading() {
        let block = heading(2, "  The **big** [plan](https://example.org)  ")

        XCTAssertEqual(buildOutline(blocks: [block]).map(\.title), ["The big plan"])
    }

    func testAHeadingWithNoTextIsNotListed() {
        let blank = heading(2, "   ")
        let real = heading(2, "Real")

        XCTAssertEqual(buildOutline(blocks: [blank, real]).map(\.title), ["Real"])
    }

    func testADocumentWithoutHeadingsHasAnEmptyOutline() {
        XCTAssertEqual(buildOutline(blocks: [paragraph("a"), paragraph("b")]), [])
        XCTAssertEqual(buildOutline(blocks: []), [])
    }

    // MARK: - Section counts

    func testMatchesCountTowardTheirSectionAndItsParents() {
        let trip = heading(1, "Trip")
        let budget = heading(2, "Budget")
        let budgetNote = paragraph("Set a budget and check the budget")
        let flights = heading(3, "Flights")
        let hotels = heading(3, "Hotels")
        let hotelNote = paragraph("hotel budget")
        let card = EditorBlock(kind: .unknown, text: "budget\nbudget")
        let days = heading(2, "Day by day")
        let dayNote = paragraph("temples")
        let blocks = [trip, budget, budgetNote, flights, hotels, hotelNote, card, days, dayNote]
        let matches = findMatches(in: blocks, query: "budget", cardBlockIDs: [card.id])

        // The "Budget" heading (1), two uses in its note (2), the note under "Hotels" (1), and one for the card (1).
        XCTAssertEqual(matches.map(\.blockID), [budget.id, budgetNote.id, budgetNote.id, hotelNote.id, card.id])

        let counts = Dictionary(
            uniqueKeysWithValues: buildOutline(blocks: blocks, matches: matches).map {
                ($0.title, $0.matchCount)
            })
        XCTAssertEqual(
            counts, ["Trip": 5, "Budget": 5, "Flights": 0, "Hotels": 2, "Day by day": 0])
    }

    func testASiblingHeadingEndsTheSectionAbove() {
        let first = heading(2, "First")
        let firstNote = paragraph("needle")
        let second = heading(2, "Second")
        let secondNote = paragraph("needle needle")
        let blocks = [first, firstNote, second, secondNote]
        let matches = findMatches(in: blocks, query: "needle")

        // Counted per occurrence so section counts agree with stepping through every match.
        XCTAssertEqual(buildOutline(blocks: blocks, matches: matches).map(\.matchCount), [1, 2])
    }

    func testMatchesBeforeTheFirstHeadingBelongToNoSection() {
        let intro = paragraph("needle up front")
        let section = heading(1, "Section")
        let blocks = [intro, section, paragraph("nothing")]
        let matches = findMatches(in: blocks, query: "needle")

        XCTAssertEqual(matches.map(\.blockID), [intro.id])
        XCTAssertEqual(buildOutline(blocks: blocks, matches: matches).map(\.matchCount), [0])
    }

    func testAnUnlistedBlankHeadingStillEndsTheSectionAbove() {
        let section = heading(2, "Section")
        let gap = heading(2, "")
        let below = paragraph("needle")
        let blocks = [section, gap, below]
        let matches = findMatches(in: blocks, query: "needle")

        XCTAssertEqual(buildOutline(blocks: blocks, matches: matches).map(\.matchCount), [0])
    }

    func testAHeadingBelowLevelThreeIsBodyTextInsideItsSection() {
        let section = heading(2, "Section")
        let deep = heading(4, "needle deep needle")
        let blocks = [section, deep]
        let matches = findMatches(in: blocks, query: "needle")

        XCTAssertEqual(matches.map(\.blockID), [deep.id, deep.id])
        XCTAssertEqual(buildOutline(blocks: blocks, matches: matches).map(\.matchCount), [2])
    }

    func testNoQueryMeansNoCounts() {
        let blocks = [heading(1, "A"), paragraph("text")]

        XCTAssertEqual(buildOutline(blocks: blocks).map(\.matchCount), [0])
    }

    // MARK: - Stepping

    func testNextAndPreviousWrapAround() {
        XCTAssertEqual(steppedMatchIndex(from: 0, by: 1, count: 3), 1)
        XCTAssertEqual(steppedMatchIndex(from: 2, by: 1, count: 3), 0)
        XCTAssertEqual(steppedMatchIndex(from: 0, by: -1, count: 3), 2)
        XCTAssertEqual(steppedMatchIndex(from: 2, by: -1, count: 3), 1)
    }

    func testSteppingFromNothingLandsOnTheNearEnd() {
        XCTAssertEqual(steppedMatchIndex(from: nil, by: 1, count: 4), 0)
        XCTAssertEqual(steppedMatchIndex(from: nil, by: -1, count: 4), 3)
    }

    func testSteppingFromAStaleIndexRestartsRatherThanTrapping() {
        // The document shrank under the position.
        XCTAssertEqual(steppedMatchIndex(from: 7, by: 1, count: 3), 0)
        XCTAssertEqual(steppedMatchIndex(from: 7, by: -1, count: 3), 2)
    }

    func testSteppingThroughNoMatchesGoesNowhere() {
        XCTAssertNil(steppedMatchIndex(from: nil, by: 1, count: 0))
        XCTAssertNil(steppedMatchIndex(from: 0, by: -1, count: 0))
    }

    func testASingleMatchStepsOntoItself() {
        XCTAssertEqual(steppedMatchIndex(from: 0, by: 1, count: 1), 0)
        XCTAssertEqual(steppedMatchIndex(from: 0, by: -1, count: 1), 0)
    }

    // MARK: - Match ranges and refresh resolution

    func testTheRangeIsWhereTheQuerySitsInTheVisibleText() {
        XCTAssertEqual(findMatchRanges(in: "Look at the map", query: "the"), [8..<11])
        // Matched the way document find matches: case- and diacritic-insensitive, trimmed.
        XCTAssertEqual(findMatchRanges(in: "Café au café", query: "cafe"), [0..<4, 8..<12])
        XCTAssertEqual(findMatchRanges(in: "  Trimmed  ", query: "  trimmed "), [2..<9])
    }

    func testNoRangeWithoutAMatchOrWithoutAQuery() {
        XCTAssertEqual(findMatchRanges(in: "Text", query: "missing"), [])
        XCTAssertEqual(findMatchRanges(in: "Text", query: "   "), [])
        XCTAssertEqual(findMatchRanges(in: "", query: "text"), [])
    }

    func testResolvedMatchIndexKeepsCurrentAcrossRefreshes() {
        let a = UUID()
        let b = UUID()
        let current = FindMatch(blockID: b, range: 10..<15)
        // New match added in an earlier block: exact match still resolves to itself at its new index.
        let inserted = [
            FindMatch(blockID: a, range: 0..<5),
            FindMatch(blockID: b, range: 0..<5),
            FindMatch(blockID: b, range: 10..<15),
        ]
        XCTAssertEqual(resolvedMatchIndex(for: current, in: inserted), 2)

        // Text inserted earlier in the same block shifted both ranges by +3: keeps the nearest occurrence in b.
        let shifted = [
            FindMatch(blockID: a, range: 0..<5),
            FindMatch(blockID: b, range: 3..<8),
            FindMatch(blockID: b, range: 13..<18),
        ]
        XCTAssertEqual(resolvedMatchIndex(for: current, in: shifted), 2)

        // Current block no longer matches: falls back to the first match.
        let gone = [FindMatch(blockID: a, range: 0..<5)]
        XCTAssertEqual(resolvedMatchIndex(for: current, in: gone), 0)
        XCTAssertEqual(resolvedMatchIndex(for: nil, in: gone), 0)
        XCTAssertNil(resolvedMatchIndex(for: current, in: []))
    }

    // MARK: - Scroll request

    func testEachScrollRequestIsDistinctEvenForTheSameTarget() {
        let id = UUID()
        let first = DocumentScrollRequest.following(nil, target: .block(id))
        let second = DocumentScrollRequest.following(first, target: .block(id))

        XCTAssertEqual(first.target, second.target)
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(second.token, first.token + 1)
    }

    // MARK: - Opened from search

    func testAPageOpenedFromSearchFindsTheWordsAsTypedThenTheFirstOneItHolds() {
        let blocks = ["Planted like a Palétte", "a wide colour palette"].map {
            EditorBlock(id: UUID(), kind: .paragraph, text: $0)
        }
        XCTAssertEqual(openingFindQuery(for: " colour palette ", in: blocks), "colour palette")
        XCTAssertEqual(openingFindQuery(for: "garden palette", in: blocks), "palette")
        XCTAssertNil(openingFindQuery(for: "garden", in: blocks), "only the title matched: no bar")
        XCTAssertNil(openingFindQuery(for: "  ", in: blocks))
    }
}
