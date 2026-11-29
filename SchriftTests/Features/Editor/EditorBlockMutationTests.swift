import XCTest

@testable import Schrift

@MainActor
final class EditorBlockMutationTests: XCTestCase {
    private func makeViewModel(blocks: [EditorBlock]) -> EditorViewModel {
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let suiteName = "EditorBlockMutationTests.\(UUID().uuidString)"
        let draftStore = signedInDraftStore(UserDefaults(suiteName: suiteName)!)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: draftStore, backgroundTasks: .noop, sleep: neverSleep)
        let viewModel = EditorViewModel(client: client, documentID: UUID(), title: "Doc", saveCoordinator: coordinator)
        viewModel.blocks = blocks
        viewModel.mode = .blocks
        return viewModel
    }

    // MARK: - Moving

    func testMovingAnImageBelowAChecklistItemReordersAndDirties() {
        let image = EditorBlock(kind: .image(alt: "Photo", url: "https://docs.example.org/media/a.jpg"))
        let item = EditorBlock(kind: .checklistItem(checked: false), text: "Buy milk")
        let viewModel = makeViewModel(blocks: [image, item])

        viewModel.moveBlock(blockID: image.id, to: 1)

        XCTAssertEqual(viewModel.blocks.map(\.id), [item.id, image.id])
        XCTAssertTrue(viewModel.isDirty)
        XCTAssertEqual(viewModel.currentMarkdown(), serializeMarkdown([item, image]))
    }

    func testMovingUpwardInsertsAtTheDestination() {
        let first = EditorBlock(kind: .paragraph, text: "A")
        let second = EditorBlock(kind: .paragraph, text: "B")
        let divider = EditorBlock(kind: .divider)
        let viewModel = makeViewModel(blocks: [first, second, divider])

        viewModel.moveBlock(blockID: divider.id, to: 0)

        XCTAssertEqual(viewModel.blocks.map(\.id), [divider.id, first.id, second.id])
    }

    func testMovingToTheSameIndexIsANoOp() {
        let first = EditorBlock(kind: .paragraph, text: "A")
        let divider = EditorBlock(kind: .divider)
        let viewModel = makeViewModel(blocks: [first, divider])

        viewModel.moveBlock(blockID: divider.id, to: 1)

        XCTAssertEqual(viewModel.blocks.map(\.id), [first.id, divider.id])
        XCTAssertFalse(viewModel.isDirty)
    }

    func testMovingPastTheEndClampsToTheLastIndex() {
        let divider = EditorBlock(kind: .divider)
        let first = EditorBlock(kind: .paragraph, text: "A")
        let second = EditorBlock(kind: .paragraph, text: "B")
        let viewModel = makeViewModel(blocks: [divider, first, second])

        viewModel.moveBlock(blockID: divider.id, to: 99)

        XCTAssertEqual(viewModel.blocks.map(\.id), [first.id, second.id, divider.id])
    }

    func testMovingAnUnknownBlockChangesNothing() {
        let first = EditorBlock(kind: .paragraph, text: "A")
        let viewModel = makeViewModel(blocks: [first])

        viewModel.moveBlock(blockID: UUID(), to: 0)

        XCTAssertEqual(viewModel.blocks.map(\.id), [first.id])
        XCTAssertFalse(viewModel.isDirty)
    }

    // MARK: - Insertion

    func testInsertBlockAfterFocusesNewBlock() {
        let block = EditorBlock(kind: .paragraph, text: "First")
        let viewModel = makeViewModel(blocks: [block])

        viewModel.insertBlock(after: block.id, kind: .bulletItem)

        XCTAssertEqual(viewModel.blocks.count, 2)
        XCTAssertEqual(viewModel.blocks[1].kind, .bulletItem)
        XCTAssertEqual(viewModel.focusedBlockID, viewModel.blocks[1].id)
    }

    func testUpdateTextAndTitleMarkDirty() {
        let block = EditorBlock(kind: .paragraph, text: "Old")
        let viewModel = makeViewModel(blocks: [block])

        viewModel.updateText(blockID: block.id, text: "New")
        XCTAssertTrue(viewModel.isDirty)
        XCTAssertEqual(viewModel.blocks[0].text, "New")

        viewModel.updateTitle("Renamed")
        XCTAssertEqual(viewModel.title, "Renamed")
    }

    // MARK: - Shortcuts and slash menu wiring

    func testTypingMarkdownPrefixConvertsParagraph() {
        let block = EditorBlock(kind: .paragraph, text: "")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id

        viewModel.updateText(blockID: block.id, text: "# ")

        XCTAssertEqual(viewModel.blocks[0].kind, .heading(level: 1))
        XCTAssertEqual(viewModel.blocks[0].text, "")
    }

    func testShortcutDoesNotFireInsideNonParagraphBlocks() {
        let block = EditorBlock(kind: .quote, text: "")
        let viewModel = makeViewModel(blocks: [block])

        viewModel.updateText(blockID: block.id, text: "- ")

        XCTAssertEqual(viewModel.blocks[0].kind, .quote)
        XCTAssertEqual(viewModel.blocks[0].text, "- ")
    }

    func testSlashTypingOpensQueryAndSelectionAppliesKind() {
        let block = EditorBlock(kind: .paragraph, text: "")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id

        viewModel.updateText(blockID: block.id, text: "/head")
        XCTAssertEqual(viewModel.slashQueryText, "head")

        viewModel.applySlashSelection(allSlashMenuItems.first { $0.id == "heading2" }!)

        XCTAssertEqual(viewModel.blocks[0].kind, .heading(level: 2))
        XCTAssertEqual(viewModel.blocks[0].text, "")
        XCTAssertNil(viewModel.slashQueryText)
    }

    func testSlashSelectionKeepsTheTextAfterTheToken() {
        let block = EditorBlock(kind: .paragraph, text: "Notes from meeting")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id
        viewModel.updateText(
            blockID: block.id, text: "/h1Notes from meeting", inputSelection: NSRange(location: 3, length: 0))
        XCTAssertEqual(viewModel.slashQueryText, "h1")

        viewModel.applySlashSelection(allSlashMenuItems.first { $0.id == "heading1" }!)

        XCTAssertEqual(viewModel.blocks[0].kind, .heading(level: 1))
        XCTAssertEqual(viewModel.blocks[0].text, "Notes from meeting")
        XCTAssertNil(viewModel.slashQueryText)
        XCTAssertEqual(viewModel.cursorRequest?.offset, 0)
    }

    func testSlashAloneBecomesAnEmptyHeading() {
        let block = EditorBlock(kind: .paragraph, text: "")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id
        viewModel.updateText(blockID: block.id, text: "/", inputSelection: NSRange(location: 1, length: 0))

        viewModel.applySlashSelection(allSlashMenuItems.first { $0.id == "heading1" }!)

        XCTAssertEqual(viewModel.blocks.map(\.kind), [.heading(level: 1)])
        XCTAssertEqual(viewModel.blocks[0].text, "")
    }

    func testSlashSelectionKeepsInlineMarksInTheKeptText() {
        let text = "/quote**bold** and *italic* [link](https://example.com) `code`"
        let block = EditorBlock(kind: .paragraph, text: text)
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id
        viewModel.selection = NSRange(location: 6, length: 0)
        viewModel.slashQueryText = "quote"

        viewModel.applySlashSelection(allSlashMenuItems.first { $0.id == "quote" }!)

        XCTAssertEqual(viewModel.blocks[0].kind, .quote)
        XCTAssertEqual(viewModel.blocks[0].text, "**bold** and *italic* [link](https://example.com) `code`")
    }

    func testSlashDividerKeepsTheTextBelowIt() {
        let block = EditorBlock(kind: .paragraph, text: "/divRest")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id
        viewModel.selection = NSRange(location: 4, length: 0)

        viewModel.applySlashSelection(allSlashMenuItems.first { $0.id == "divider" }!)

        XCTAssertEqual(viewModel.blocks.map(\.kind), [.divider, .paragraph])
        XCTAssertEqual(viewModel.blocks[1].text, "Rest")
        XCTAssertEqual(viewModel.focusedBlockID, block.id)
    }

    func testSlashMenuFollowsTheCaretNotTheWholeParagraph() {
        let block = EditorBlock(kind: .paragraph, text: "")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id

        // "/" typed in front of existing text: the query ends at the caret.
        viewModel.updateText(
            blockID: block.id, text: "/Notes from meeting", inputSelection: NSRange(location: 1, length: 0))
        XCTAssertEqual(viewModel.slashQueryText, "")

        // Moving the caret past a space closes the menu.
        viewModel.selection = NSRange(location: 8, length: 0)
        viewModel.refreshSlashQuery()
        XCTAssertNil(viewModel.slashQueryText)
    }

    func testSlashQueryClearsWhenSlashRemoved() {
        let block = EditorBlock(kind: .paragraph, text: "")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id

        viewModel.updateText(blockID: block.id, text: "/")
        XCTAssertEqual(viewModel.slashQueryText, "")

        viewModel.updateText(blockID: block.id, text: "")
        XCTAssertNil(viewModel.slashQueryText)
    }

    // MARK: - Formatting actions

    func testInsertDividerBelowFocusedAddsTrailingParagraph() {
        let block = EditorBlock(kind: .paragraph, text: "Body")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id

        viewModel.insertDividerBelowFocused()

        XCTAssertEqual(viewModel.blocks.map(\.kind), [.paragraph, .divider, .paragraph])
        XCTAssertEqual(viewModel.focusedBlockID, viewModel.blocks[2].id)
    }

    func testShortcutKeepsCaretAtTypingPosition() {
        // Typing "# " at the start of an existing paragraph must not fling
        // the caret to the end of the block.
        let block = EditorBlock(kind: .paragraph, text: "Title")
        let viewModel = makeViewModel(blocks: [block])
        viewModel.focusedBlockID = block.id
        viewModel.selection = NSRange(location: 2, length: 0)

        viewModel.updateText(blockID: block.id, text: "# Title")

        XCTAssertEqual(viewModel.blocks[0].kind, .heading(level: 1))
        XCTAssertEqual(viewModel.blocks[0].text, "Title")
        XCTAssertEqual(viewModel.cursorRequest?.offset, 0)
    }
}
