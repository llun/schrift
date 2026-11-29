import XCTest

@testable import Schrift

/// Images, attachments and link lines nested under a list item: the pure rules in
/// `EditorBlock.swift` (`blockNestsAsLeaf`, `nestingBase`, the normalization,
/// `leafIndentRange` and the leaf indent/outdent) and the editor intents built on them.
@MainActor
final class LeafNestingTests: XCTestCase {
    private func item(_ text: String, _ indent: Int = 0) -> EditorBlock {
        EditorBlock(kind: .checklistItem(checked: false), text: text, indent: indent)
    }

    private func photo(_ name: String = "p", _ indent: Int = 0) -> EditorBlock {
        EditorBlock(kind: .image(alt: name, url: "https://docs.example.org/media/\(name).jpg"), indent: indent)
    }

    // MARK: - Which blocks nest

    func testImagesAttachmentsAndLinkLinesNestButOtherBlocksDoNot() {
        XCTAssertTrue(blockNestsAsLeaf(photo()))
        XCTAssertTrue(blockNestsAsLeaf(EditorBlock(kind: .attachment(name: "r", url: "https://x/r.pdf"))))
        XCTAssertTrue(blockNestsAsLeaf(EditorBlock(kind: .paragraph, text: "[r](https://x/r.pdf)")))
        XCTAssertFalse(blockNestsAsLeaf(EditorBlock(kind: .paragraph, text: "prose")))
        XCTAssertFalse(blockNestsAsLeaf(EditorBlock(kind: .paragraph, text: "[r](https://x/r.pdf) and more")))
        XCTAssertFalse(blockNestsAsLeaf(EditorBlock(kind: .paragraph, text: "[a\nb](https://x/r.pdf)")))
        XCTAssertFalse(blockNestsAsLeaf(EditorBlock(kind: .divider)))
        XCTAssertFalse(blockNestsAsLeaf(item("a")))
    }

    // MARK: - Normalization

    func testANestedLeafStaysUnderTheListItemAbove() {
        let blocks = [
            item("a"), photo("p", 1), EditorBlock(kind: .paragraph, text: "[r](https://x/r.pdf)", indent: 1),
            photo("q", 3),
        ]
        XCTAssertEqual(normalizedListIndents(blocks).map(\.indent), [0, 1, 1, 1])
    }

    func testALeafWithNoListItemAboveIsFlattened() {
        XCTAssertEqual(normalizedListIndents([photo("p", 1)]).map(\.indent), [0])
        XCTAssertEqual(
            normalizedListIndents([EditorBlock(kind: .paragraph, text: "p"), photo("q", 1)]).map(\.indent), [0, 0])
        XCTAssertEqual(
            normalizedListIndents([item("a"), EditorBlock(kind: .paragraph, text: "prose", indent: 1)]).map(\.indent),
            [0, 0], "only a link line nests; prose does not")
    }

    func testALeafHasNoChildren() {
        XCTAssertEqual(normalizedListIndents([item("a"), photo("p", 1), item("b", 2)]).map(\.indent), [0, 1, 1])
    }

    /// A document with no nested leaves normalizes exactly as before: a flat leaf
    /// after an item still ends the list's nesting.
    func testAFlatLeafStillEndsTheListsNesting() {
        XCTAssertEqual(normalizedListIndents([item("a"), photo(), item("b", 1)]).map(\.indent), [0, 0, 0])
    }

    // MARK: - Subtrees, numbering and list-item indent

    func testAListItemsSubtreeCarriesItsNestedLeaves() {
        let blocks = [item("z"), item("a"), photo("p", 1), item("b", 1), photo("q", 2), item("c")]
        XCTAssertEqual(listSubtreeEnd(of: 1, in: blocks), 5)
        XCTAssertEqual(shiftingListItem(at: 1, by: 1, in: blocks)?.map(\.indent), [0, 1, 2, 2, 3, 0])
    }

    func testAnItemCanIndentUnderTheNestedLeafAboveIt() {
        let blocks = [item("a"), photo("p", 1), item("b")]
        XCTAssertTrue(canIndentListItem(at: 2, in: blocks))
        XCTAssertEqual(shiftingListItem(at: 2, by: 1, in: blocks)?.map(\.indent), [0, 1, 1])
        XCTAssertFalse(canIndentListItem(at: 2, in: [item("a"), photo(), item("b")]), "a flat leaf is no parent")
    }

    func testANestedLeafDoesNotRestartTheNumbering() {
        let blocks = [
            EditorBlock(kind: .numberedItem, text: "one"), photo("p", 1),
            EditorBlock(kind: .numberedItem, text: "two"),
        ]
        XCTAssertEqual(numberedIndex(of: 2, in: blocks), 2)
        XCTAssertEqual(numberedIndex(of: 2, in: [blocks[0], photo(), blocks[2]]), 1, "a flat leaf still ends the run")
    }

    // MARK: - Leaf indent and outdent

    func testALeafsIndentRangeIsBoundedByTheBlocksAroundIt() {
        XCTAssertEqual(leafIndentRange(at: 1, in: [item("a"), photo()]), 0...1)
        XCTAssertEqual(leafIndentRange(at: 1, in: [EditorBlock(kind: .paragraph, text: "x"), photo()]), 0...0)
        XCTAssertEqual(leafIndentRange(at: 0, in: [photo()]), 0...0)
        // A nested sibling after it — leaf or item — pins its lower bound.
        XCTAssertEqual(leafIndentRange(at: 1, in: [item("a"), photo("p", 1), photo("q", 1)]), 1...1)
        XCTAssertEqual(leafIndentRange(at: 1, in: [item("a"), photo("p", 1), item("b", 1)]), 1...1)
        XCTAssertNil(leafIndentRange(at: 0, in: [item("a")]))
    }

    func testIndentingALeafNestsItUnderTheItemAbove() {
        let blocks = [item("a"), photo()]
        XCTAssertTrue(canIndentLeaf(at: 1, in: blocks))
        let indented = indentingLeaf(at: 1, in: blocks)
        XCTAssertEqual(indented?.map(\.indent), [0, 1])
        XCTAssertNil(indentingLeaf(at: 1, in: indented ?? []), "no deeper than one level under the item")
        XCTAssertNil(indentingLeaf(at: 0, in: blocks), "a list item is not a leaf")
    }

    func testOutdentingALeafWithNothingAfterItMovesItInPlace() {
        let blocks = [item("a"), photo("p", 1), item("c")]
        XCTAssertTrue(canOutdentLeaf(at: 1, in: blocks))
        XCTAssertEqual(outdentingLeaf(at: 1, in: blocks)?.map(\.indent), [0, 0, 0])
        XCTAssertNil(outdentingLeaf(at: 1, in: [item("a"), photo()]), "a flat leaf can't go further out")
    }

    /// Outdenting in place would strand the siblings after it; the leaf moves past
    /// its parent's subtree instead, one level out.
    func testOutdentingALeafWithSiblingsAfterItMovesItPastThem() {
        let a = item("a")
        let p = photo("p", 1)
        let b = item("b", 1)
        let c = item("c")
        let result = outdentingLeaf(at: 1, in: [a, p, b, c])
        XCTAssertEqual(result?.map(\.id), [a.id, b.id, p.id, c.id])
        XCTAssertEqual(result?.map(\.indent), [0, 1, 0, 0])
    }

    func testOutdentingADeepLeafLandsUnderItsGrandparent() {
        let blocks = [item("a"), item("b", 1), photo("p", 2), photo("q", 2), item("c", 1), item("d")]
        let result = outdentingLeaf(at: 2, in: blocks)
        XCTAssertEqual(result?.map(\.id), [0, 1, 3, 2, 4, 5].map { blocks[$0].id })
        XCTAssertEqual(result?.map(\.indent), [0, 1, 2, 1, 1, 0])
    }
    // MARK: - Detaching unnestable blocks

    private let linkURL = "https://x/r.pdf"

    private func link(_ text: String? = nil, _ indent: Int = 1) -> EditorBlock {
        EditorBlock(kind: .paragraph, text: text ?? "[r](\(linkURL))", indent: indent)
    }

    func testDetachingMovesOnlyTheListedUnnestableBlocksPastTheirNestedRun() {
        let a = item("a")
        let first = link("prose", 1)
        let second = link("", 1)
        let p = photo("p", 1)
        let b = item("b")
        let blocks = [a, first, second, p, b]

        let result = detachingUnnestableBlocks([first.id, second.id], in: blocks)
        XCTAssertEqual(result.map(\.id), [a.id, p.id, first.id, second.id, b.id], "moved together, in order")
        XCTAssertEqual(result.map(\.indent), [0, 1, 0, 0, 0])

        XCTAssertEqual(
            detachingUnnestableBlocks([first.id], in: [a, link(nil, 1), p]).map(\.indent), [0, 1, 1],
            "an unlisted block is not touched")
        let stillALink = link(nil, 1)
        XCTAssertEqual(
            detachingUnnestableBlocks([stillALink.id], in: [a, stillALink, p]).map(\.id), [a.id, stillALink.id, p.id],
            "a link line still nests")
    }
}
