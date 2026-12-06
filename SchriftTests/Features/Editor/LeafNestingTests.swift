import XCTest

@testable import Schrift
@testable import SchriftCore

/// Images, attachments and link lines nested under a list item: the pure rules in
/// `EditorBlock.swift` (`blockNestsAsLeaf`, `nestingBase`, the normalization) and the
/// numbering that skips them.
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

    // MARK: - Numbering

    func testANestedLeafDoesNotRestartTheNumbering() {
        let blocks = [
            EditorBlock(kind: .numberedItem, text: "one"), photo("p", 1),
            EditorBlock(kind: .numberedItem, text: "two"),
        ]
        XCTAssertEqual(numberedIndex(of: 2, in: blocks), 2)
        XCTAssertEqual(numberedIndex(of: 2, in: [blocks[0], photo(), blocks[2]]), 1, "a flat leaf still ends the run")
    }
}
