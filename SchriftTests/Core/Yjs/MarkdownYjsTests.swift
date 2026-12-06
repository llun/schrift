import XCTest

@testable import Schrift
@testable import SchriftCore

/// Tests the markdown → BlockNote block mapping (`MarkdownYjs.blockNoteBlocks`).
/// The Yjs byte encoding those blocks produce is covered by `YjsEncoderTests`,
/// and the full markdown→Yjs→markdown fidelity is validated offline against the
/// real BlockNote library.
final class MarkdownYjsTests: XCTestCase {
    /// The server origin these tests classify attachments against. Most tests
    /// pass no attachment link, for which it makes no difference.
    private let serverOrigin = "https://docs.example.org"

    private func nodes(_ markdown: String) -> [String] {
        MarkdownYjs.blockNoteBlocks(from: markdown, serverOrigin: serverOrigin).map(\.node)
    }
    private func firstBlock(_ markdown: String) -> BlockNoteBlock {
        guard let block = MarkdownYjs.blockNoteBlocks(from: markdown, serverOrigin: serverOrigin).first else {
            XCTFail("markdown must map to at least one block: \(markdown)")
            return BlockNoteBlock(node: "", props: [], runs: [], id: "")
        }
        return block
    }
    private func prop(_ block: BlockNoteBlock, _ key: String) -> YAnyValue? {
        block.props.first { $0.key == key }?.value
    }

    func testEmptyMarkdownProducesOneEmptyParagraph() {
        let blocks = MarkdownYjs.blockNoteBlocks(from: "", serverOrigin: serverOrigin)
        XCTAssertEqual(blocks.count, 1)
        XCTAssertEqual(blocks[0].node, "paragraph")
        XCTAssertTrue(blocks[0].runs.isEmpty)
    }

    func testBlockKindsMapToBlockNoteNodes() {
        XCTAssertEqual(nodes("# H1"), ["heading"])
        XCTAssertEqual(nodes("plain"), ["paragraph"])
        XCTAssertEqual(nodes("- a\n- b"), ["bulletListItem", "bulletListItem"])
        XCTAssertEqual(nodes("1. a\n2. b"), ["numberedListItem", "numberedListItem"])
        XCTAssertEqual(nodes("- [ ] a"), ["checkListItem"])
        XCTAssertEqual(nodes("> q"), ["quote"])
        XCTAssertEqual(nodes("```\ncode\n```"), ["codeBlock"])
        XCTAssertEqual(nodes("---"), ["divider"])
        XCTAssertEqual(nodes("![alt](https://example.com/a.png)"), ["image"])
    }

    /// The bug this PR fixes: a standalone image used to fall into `.unknown` and
    /// encode as a literal-text paragraph, so a web-authored image was flattened
    /// to the raw `![…](…)` string on the first in-app save. It must now map to a
    /// real `image` leaf node carrying the url — never a paragraph of text.
    func testStandaloneImageMarkdownMapsToImageNodeNotLiteralText() {
        let markdown = "![photo](https://example.com/p.jpg)"
        XCTAssertEqual(nodes(markdown), ["image"])
        let block = firstBlock(markdown)
        XCTAssertEqual(prop(block, "url"), .string("https://example.com/p.jpg"))
        XCTAssertEqual(prop(block, "name"), .string("photo"))
        XCTAssertEqual(prop(block, "previewWidth"), .undefined)
        XCTAssertTrue(block.runs.isEmpty, "image is a leaf — it must carry no literal text runs")
    }

    /// Props are an *ordered* tuple array: their order is the order of the emitted
    /// Yjs bytes. `YjsEncoderTests.testImageBlockIsLeafWithProps` locks the byte
    /// layout for one hardcoded prop order, but nothing there constrains what
    /// `map` actually produces — reordering these would keep the golden green
    /// while every real save emitted bytes the golden never validated. Pin the
    /// order (and the absence of `textColor`) here, at the mapping.
    func testImageBlockPropOrderMatchesTheGoldenFixture() {
        let block = firstBlock("![photo](https://example.com/p.jpg)")
        XCTAssertEqual(
            block.props.map(\.key),
            ["textAlignment", "backgroundColor", "name", "url", "caption", "showPreview", "previewWidth"])
    }

    func testHeadingCarriesLevel() {
        XCTAssertEqual(prop(firstBlock("### Three"), "level"), .int(3))
        XCTAssertEqual(prop(firstBlock("###### Six"), "level"), .int(6))
    }

    func testChecklistCheckedState() {
        XCTAssertEqual(prop(firstBlock("- [ ] todo"), "checked"), .bool(false))
        XCTAssertEqual(prop(firstBlock("- [x] done"), "checked"), .bool(true))
    }

    func testCodeBlockLanguageDefaultsToText() {
        XCTAssertEqual(prop(firstBlock("```\ncode\n```"), "language"), .string("text"))
        XCTAssertEqual(prop(firstBlock("```swift\ncode\n```"), "language"), .string("swift"))
    }

    func testDividerHasNoText() {
        let block = firstBlock("---")
        XCTAssertEqual(block.node, "divider")
        XCTAssertTrue(block.runs.isEmpty)
    }

    func testInlineMarkdownBecomesStyledRuns() {
        let block = firstBlock("say **hi**")
        XCTAssertEqual(block.runs.map(\.text), ["say ", "hi"])
        XCTAssertEqual(block.runs[1].marks.map(\.key), ["bold"])
    }

    func testEncodeProducesValidYjsUpdateHeader() {
        // A v1 update begins with the number of clients (0x01 for one client).
        let data = MarkdownYjs.encode(markdown: "# Title\n\nbody", serverOrigin: serverOrigin, clientID: 1)
        XCTAssertEqual(data.first, 0x01)
        XCTAssertGreaterThan(data.count, 20)
    }

    func testBlockNoteBlocksFromEditorBlocksPreservesStableIDs() {
        let a = EditorBlock(kind: .paragraph, text: "Alpha")
        let b = EditorBlock(kind: .heading(level: 1), text: "Beta")
        let result = MarkdownYjs.blockNoteBlocks(from: [a, b])
        XCTAssertEqual(result.map(\.id), [a.id.uuidString.lowercased(), b.id.uuidString.lowercased()])
        XCTAssertEqual(result.map(\.node), ["paragraph", "heading"])
    }

    func testBlockNoteBlocksFromEmptyEditorBlocksFallsBackToOneParagraph() {
        let result = MarkdownYjs.blockNoteBlocks(from: [])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.node, "paragraph")
    }

    /// Calling the `[EditorBlock]` overload twice on the *same* array must
    /// yield identical ids — that stability is the whole point of Task 1
    /// (the live write path's `old` baseline has to line up across edits).
    func testBlockNoteBlocksFromEditorBlocksIsStableAcrossRepeatedCalls() {
        let blocks = [EditorBlock(kind: .paragraph, text: "Alpha"), EditorBlock(kind: .quote, text: "Beta")]
        let first = MarkdownYjs.blockNoteBlocks(from: blocks)
        let second = MarkdownYjs.blockNoteBlocks(from: blocks)
        XCTAssertEqual(first.map(\.id), second.map(\.id))
    }

    /// `.unknown` blocks are the one case `map` doesn't reuse `EditorBlock.id`
    /// for (it can split one block into N literal-text paragraphs, so a single
    /// id wouldn't make sense) — it mints a fresh id per line, unchanged from
    /// the markdown-parse path. This is exactly why a document containing an
    /// `.unknown` block never qualifies as fully-modeled and so never enters
    /// the live write path — this overload's id-stability guarantee doesn't
    /// extend to it.
    func testUnknownBlockMintsFreshIDsNotTheEditorBlockID() {
        let block = EditorBlock(kind: .unknown, text: "| a | b |\n| - | - |")
        let result = MarkdownYjs.blockNoteBlocks(from: [block])
        XCTAssertEqual(result.count, 2)
        for mapped in result {
            XCTAssertNotEqual(mapped.id, block.id.uuidString.lowercased())
        }
    }

    /// The String overload is a thin wrapper (`blockNoteBlocks(from:
    /// parseEditorBlocks(markdown))`) — same markdown produces the same node
    /// shape either way. It does **not** produce the same ids as a second,
    /// independent `parseEditorBlocks` call on the same markdown: each parse
    /// mints its own fresh `EditorBlock.id`s (`EditorBlock.init`'s default
    /// `id: UUID = UUID()` is evaluated per call), so two parses of identical
    /// text never share ids. That instability is precisely the defect the
    /// `[EditorBlock]` overload exists to avoid — the live write path must
    /// feed it the editor's *actual*, already-parsed `blocks`, never a fresh
    /// re-parse of `currentMarkdown()`.
    func testStringOverloadRoutesThroughEditorBlockOverload() {
        let markdown = "Alpha\n\n# Beta"
        let blocks = parseEditorBlocks(markdown)
        let viaBlocks = MarkdownYjs.blockNoteBlocks(from: blocks)
        let viaString = MarkdownYjs.blockNoteBlocks(from: markdown, serverOrigin: serverOrigin)
        XCTAssertEqual(viaString.map(\.node), viaBlocks.map(\.node))
        XCTAssertNotEqual(
            viaString.map(\.id), blocks.map { $0.id.uuidString.lowercased() },
            "the String overload re-parses internally and mints its own ids, independent of any earlier parse")
    }

    // MARK: - File attachments

    private var attachmentURL: String {
        "\(serverOrigin)/media/11111111-1111-4111-8111-111111111111/attachments/"
            + "22222222-2222-4222-8222-222222222222.pdf"
    }

    func testAttachmentLinkMapsToAFileNode() {
        let block = firstBlock("[Q3 report.pdf](\(attachmentURL))")
        XCTAssertEqual(block.node, "file")
        XCTAssertTrue(block.runs.isEmpty, "a file block is a leaf: no inline runs")
    }

    /// Prop **order** is part of the wire format, and the golden fixture cannot
    /// catch a reordering here because it hand-builds its own props. This pins
    /// the mapping itself, exactly as `testImageBlockPropOrderMatchesTheGoldenFixture`
    /// does for images.
    func testFilePropOrderAndValuesMatchTheGoldenFixture() {
        let block = firstBlock("[Q3 report.pdf](\(attachmentURL))")
        XCTAssertEqual(block.props.map(\.key), ["backgroundColor", "name", "url", "caption"])
        XCTAssertEqual(prop(block, "backgroundColor"), .string("default"))
        XCTAssertEqual(prop(block, "name"), .string("Q3 report.pdf"))
        XCTAssertEqual(prop(block, "url"), .string(attachmentURL))
        XCTAssertEqual(prop(block, "caption"), .string(""))
    }

    /// The `pdf` node is deliberately never emitted — its `showPreview` defaults
    /// to true, and such a block exports to nothing through the server's
    /// markdown exporter, so the app would stop seeing it and the next
    /// full-overwrite save would destroy it.
    func testAPDFAttachmentIsStillAFileNodeNotAPDFNode() {
        XCTAssertEqual(firstBlock("[report.pdf](\(attachmentURL))").node, "file")
    }

    func testAnEmptyAttachmentLabelMapsToAnEmptyName() {
        XCTAssertEqual(prop(firstBlock("[](\(attachmentURL))"), "name"), .string(""))
    }

    /// Without an origin the identical markdown is a paragraph carrying a link —
    /// which is exactly what every caller that does not pass one (the round-trip
    /// checks, the projection self-check) must keep producing.
    func testWithoutAServerOriginTheSameLinkStaysAParagraph() {
        let markdown = "[Q3 report.pdf](\(attachmentURL))"
        XCTAssertEqual(MarkdownYjs.blockNoteBlocks(from: markdown, serverOrigin: "").map(\.node), ["paragraph"])
        XCTAssertEqual(MarkdownYjs.blockNoteBlocks(from: markdown, serverOrigin: serverOrigin).map(\.node), ["file"])
    }

    func testAnOffOriginLinkOfTheSameShapeStaysAParagraph() {
        let foreign =
            "https://files.example/media/11111111-1111-4111-8111-111111111111/attachments/"
            + "22222222-2222-4222-8222-222222222222.pdf"
        XCTAssertEqual(nodes("[x](\(foreign))"), ["paragraph"])
    }

    func testAttachmentBlocksKeepTheirEditorIDs() {
        // The live write path diffs by id; a re-parse would mint new ones.
        let block = EditorBlock(kind: .attachment(name: "f", url: attachmentURL))
        let mapped = MarkdownYjs.blockNoteBlocks(from: [block])
        XCTAssertEqual(mapped.map(\.id), [block.id.uuidString.lowercased()])
    }

    // MARK: - Nested lists

    /// The web editor's own markdown export for a two-level list (captured from
    /// `blocksToMarkdownLossy`, BlockNote 0.51.4) maps back to the same tree the
    /// web stored — children nested under their item, siblings after a nested
    /// group back at the parent's level — never flattened, never literal text.
    func testTheWebExportOfANestedListMapsBackToTheSameTree() {
        let blocks = MarkdownYjs.blockNoteBlocks(
            from: "* A\n  * B\n    * [ ] C\n  1. N\n* D\n", serverOrigin: serverOrigin)
        XCTAssertEqual(blocks.map(\.node), ["bulletListItem", "bulletListItem"])
        XCTAssertEqual(blocks[0].children.map(\.node), ["bulletListItem", "numberedListItem"])
        XCTAssertEqual(blocks[0].children[0].children.map(\.node), ["checkListItem"])
        XCTAssertEqual(blocks[0].children[0].children[0].runs, [InlineRun("C")])
        XCTAssertTrue(blocks[0].children[1].children.isEmpty)
        XCTAssertTrue(blocks[1].children.isEmpty)
        XCTAssertEqual(blocks[1].runs, [InlineRun("D")])
    }

    func testNestedEditorBlocksKeepTheirIDsInTheTree() {
        let parent = EditorBlock(kind: .bulletItem, text: "p")
        let child = EditorBlock(kind: .checklistItem(checked: true), text: "c", indent: 1)
        let mapped = MarkdownYjs.blockNoteBlocks(from: [parent, child])
        XCTAssertEqual(mapped.map(\.id), [parent.id.uuidString.lowercased()])
        XCTAssertEqual(mapped[0].children.map(\.id), [child.id.uuidString.lowercased()])
    }

    /// An indent the position can't support (a list item under a paragraph) is
    /// normalized away rather than dropped: the item is written at the top level.
    func testAnUnsupportedIndentIsWrittenAtTheTopLevel() {
        let paragraph = EditorBlock(kind: .paragraph, text: "p")
        let stray = EditorBlock(kind: .bulletItem, text: "b", indent: 2)
        let mapped = MarkdownYjs.blockNoteBlocks(from: [paragraph, stray])
        XCTAssertEqual(mapped.map(\.node), ["paragraph", "bulletListItem"])
        XCTAssertTrue(mapped.allSatisfy { $0.children.isEmpty })
    }

    // MARK: - Nested leaves

    /// The app's spelling of a photo and a file nested under a checklist item maps
    /// to the tree BlockNote stores: leaf children of the item, a sibling after.
    /// `YjsEncoderTests.testListItemLeafChildrenGoInANestedBlockGroup` pins the bytes.
    func testLeavesNestedUnderAListItemBecomeItsChildren() {
        let media = "https://docs.example.test/media/11111111-1111-4111-8111-111111111111/attachments/"
        let image = media + "22222222-2222-4222-8222-222222222222.jpg"
        let pdf = media + "33333333-3333-4333-8333-333333333333.pdf"
        let blocks = MarkdownYjs.blockNoteBlocks(
            from: "- [ ] Task\n  ![photo.jpg](\(image))\n  [report.pdf](\(pdf))\n- [ ] Next\n",
            serverOrigin: "https://docs.example.test")

        XCTAssertEqual(blocks.map(\.node), ["checkListItem", "checkListItem"])
        XCTAssertEqual(blocks.map(\.runs), [[InlineRun("Task")], [InlineRun("Next")]])
        XCTAssertEqual(blocks[0].children.map(\.node), ["image", "file"])
        XCTAssertTrue(blocks[0].children.allSatisfy { $0.children.isEmpty }, "a leaf has no children")
        XCTAssertTrue(blocks[1].children.isEmpty)
        XCTAssertEqual(prop(blocks[0].children[0], "url"), .string(image))
        XCTAssertEqual(prop(blocks[0].children[0], "name"), .string("photo.jpg"))
        XCTAssertEqual(prop(blocks[0].children[1], "url"), .string(pdf))
        XCTAssertEqual(prop(blocks[0].children[1], "name"), .string("report.pdf"))
    }

    /// The server's flattened export of the same document stays flat.
    func testTheFlattenedExportOfNestedLeavesStaysFlat() {
        let blocks = MarkdownYjs.blockNoteBlocks(
            from: "* [ ] Task\n\n![p](https://docs.example.org/media/p.jpg)\n\n* [ ] Next\n",
            serverOrigin: serverOrigin)
        XCTAssertEqual(blocks.map(\.node), ["checkListItem", "image", "checkListItem"])
        XCTAssertTrue(blocks.allSatisfy { $0.children.isEmpty })
    }
}
