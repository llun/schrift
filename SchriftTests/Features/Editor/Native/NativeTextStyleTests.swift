import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// The formatting bar's style menu: the slash menu's own list split into "Turn into" and "Insert",
/// converting the caret block through the slash menu's command (no "/query" to consume), and where
/// Undo and Redo sit per platform and width.
@MainActor
final class NativeTextStyleTests: NativeEditingTestCase {
    private func item(_ id: String) throws -> SlashMenuItem {
        try XCTUnwrap(NativeInputCoordinator.slashItems.first { $0.id == id }, id)
    }

    private func caret(_ harness: Harness, _ id: String, _ offset: Int, length: Int = 0) throws {
        setSelection(harness, NSRange(location: try location(harness.session, id, offset), length: length))
    }

    private func canType(_ harness: Harness) -> Bool { harness.input.canApplyStyle }

    // MARK: - The menu's items

    func testTheMenuIsTheSlashItemsSplitByWhatChoosingOneDoes() {
        let items = NativeInputCoordinator.slashItems
        // The bar's menu is the slash menu's list: "Link a page" needs a "/query" to consume.
        let menu = nativeTextStyleMenu(items: items + [linkPageSlashItem])
        XCTAssertEqual(
            (menu.turnInto + menu.insert + menu.more).map(\.id), items.map(\.id),
            "one list, split, in the / menu's order")
        XCTAssertEqual(
            menu.turnInto.map(\.id), items.filter { NativeInputCoordinator.slashType($0.action) != nil }.map(\.id),
            "a type conversion is exactly what has a slash type")
        XCTAssertEqual(menu.insert.count, nativeTextStyleMaxInsertRows, "the menu holds at most this many inserts")
        XCTAssertEqual(
            (menu.insert + menu.more).map(\.id),
            items.filter { NativeInputCoordinator.slashType($0.action) == nil }.map(\.id),
            "everything else inserts, the tail under More")
        XCTAssertFalse(menu.turnInto.isEmpty)
        XCTAssertFalse(menu.more.isEmpty, "the / menu's inserts are longer than the menu shows")
    }

    // MARK: - The current type

    func testTheCurrentTypeIsMarkedFromTheBlocksOwnNodeAndProps() {
        let items = NativeInputCoordinator.slashItems
        func current(_ node: String, _ props: [ProjectedProp] = []) -> String? {
            nativeTextStyleCurrentID(node: node, props: props, items: items)
        }
        XCTAssertEqual(current("paragraph"), "paragraph")
        XCTAssertEqual(current("heading", [ProjectedProp(key: "level", value: .int(2))]), "heading2")
        XCTAssertEqual(
            current("heading", [ProjectedProp(key: "level", value: .int(1))]), "heading1",
            "a plain level-1 heading is Heading 1")
        XCTAssertEqual(
            current(
                "heading",
                [
                    ProjectedProp(key: "level", value: .int(1)),
                    ProjectedProp(key: "isToggleable", value: .bool(true)),
                ]), "toggleHeading", "a toggle heading is its own item, not Heading 1")
        XCTAssertNil(current("divider"), "a block the menu does not convert marks nothing")
    }

    // MARK: - Undo and Redo's place

    func testUndoAndRedoLeaveTheBarOnlyOnARegularWidthIPad() {
        let cases: [(isMac: Bool, sizeClass: UserInterfaceSizeClass?, bar: Bool, toolbar: Bool)] = [
            (false, .compact, true, false),
            (false, nil, true, false),
            (false, .regular, false, true),
            (true, .regular, false, false),
            (true, .compact, false, false),
        ]
        for one in cases {
            let surfaces = nativeHistorySurfaces(isMac: one.isMac, sizeClass: one.sizeClass)
            XCTAssertEqual(surfaces.bar, one.bar, "bar, Mac \(one.isMac), \(String(describing: one.sizeClass))")
            XCTAssertEqual(
                surfaces.toolbar, one.toolbar, "toolbar, Mac \(one.isMac), \(String(describing: one.sizeClass))")
        }
    }

    // MARK: - Turning a block into another

    func testTurningABlockIntoAnotherTypeKeepsItsTextAndIsOneStep() async throws {
        let harness = try await makeHarness([paragraph("p", "Some text")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        try caret(harness, "p", 4)
        let quote = try item("quote")
        let applied = await harness.run { harness.input.applyStyleItem(quote) }
        XCTAssertTrue(applied)
        XCTAssertEqual(try block(session, "p").node, "quote")
        XCTAssertEqual(texts(session), ["Some text"], "the text stays")
        XCTAssertEqual(
            harness.log.commands.last?.kind, .blockType(node: "quote", props: [], removing: 0..<0),
            "the slash menu's own command, consuming nothing")
        XCTAssertEqual(
            harness.view.selectedRange, NSRange(location: try location(session, "p", 4), length: 0),
            "the caret stays where it was in the block")
        try await assertConsistent(harness, localCommands: 1)

        let undone = await harness.run { harness.input.undo() }
        XCTAssertTrue(undone, "one undo step, the whole conversion")
        XCTAssertEqual(try block(session, "p").node, "paragraph")
        XCTAssertEqual(texts(session), ["Some text"])
        try await assertConsistent(harness, localCommands: 2)
    }

    func testTurningAHeadingIntoTextKeepsTheBlockItsTextAndItsMarks() async throws {
        let harness = try await makeHarness([
            BlockNoteBlock(
                node: "heading",
                props: Self.paragraphProps + [("level", .int(2)), ("isToggleable", .bool(false))],
                runs: [InlineRun("Title", marks: [(key: "bold", valueJSON: "true")])], id: "h"),
            paragraph("p", "After"),
        ])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        try caret(harness, "h", 2)
        let plain = try item("paragraph")
        XCTAssertEqual(harness.input.caretStyleItemID, "heading2", "the menu marks the heading")
        let applied = await harness.run { harness.input.applyStyleItem(plain) }
        XCTAssertTrue(applied)
        let converted = try block(session, "h")
        XCTAssertEqual(converted.node, "paragraph", "a heading converts too, not only a paragraph")
        XCTAssertEqual(text(of: converted), "Title")
        XCTAssertEqual(converted.runs.first?.marks.map(\.key), ["bold"], "the marks come with the text")
        XCTAssertEqual(harness.input.caretStyleItemID, "paragraph", "and the menu now marks Text")
        try await assertConsistent(harness, localCommands: 1)
    }

    // MARK: - Inserting

    func testInsertLandsAfterABlockWithTextAndGivesWayToAnEmptyOne() async throws {
        let divider = try item("divider")
        let withText = try await makeHarness([paragraph("p", "Above")])
        addTeardownBlock { await withText.close() }
        try caret(withText, "p", 2)
        let withTextApplied = await withText.run { withText.input.applyStyleItem(divider) }
        XCTAssertTrue(withTextApplied)
        XCTAssertEqual(withText.session.surface.blocks.map(\.node), ["paragraph", "divider", "paragraph"])
        XCTAssertEqual(texts(withText.session).first, "Above", "the block keeps its text")
        try await assertConsistent(withText, localCommands: 1)

        let empty = try await makeHarness([paragraph("p", "Above"), paragraph("s", "")])
        addTeardownBlock { await empty.close() }
        try caret(empty, "s", 0)
        let emptyApplied = await empty.run { empty.input.applyStyleItem(divider) }
        XCTAssertTrue(emptyApplied)
        XCTAssertEqual(empty.session.surface.blocks.map(\.node), ["paragraph", "divider", "paragraph"])
        XCTAssertEqual(empty.session.surface.blocks[1].id, "s", "the empty paragraph's place is the divider's")
        try await assertConsistent(empty, localCommands: 1)
    }

    /// The caret may be in any prose block: a heading keeps its text, or its empty line, and the
    /// new block comes after it.
    func testEveryInsertLandsAfterAHeadingWhichStaysAsItIs() async throws {
        for text in ["Title", ""] {
            for id in ["divider", "table", "twoColumns", "mediaImage", "diagram"] {
                guard let insert = NativeInputCoordinator.slashItems.first(where: { $0.id == id }) else {
                    XCTFail("no item \(id)")
                    continue
                }
                let harness = try await makeHarness([
                    BlockNoteBlock(
                        node: "heading",
                        props: Self.paragraphProps + [("level", .int(2)), ("isToggleable", .bool(false))],
                        runs: text.isEmpty ? [] : [InlineRun(text, marks: [])], id: "h"),
                    paragraph("p", "After"),
                ])
                try caret(harness, "h", 0)
                XCTAssertTrue(harness.input.canApplyStyleItem(insert), id)
                let applied = await harness.run { harness.input.applyStyleItem(insert) }
                XCTAssertTrue(applied, id)
                let nodes = harness.session.surface.blocks.map(\.node)
                XCTAssertEqual(nodes.first, "heading", "\(id) after \(text)")
                XCTAssertEqual(nodes.last, "paragraph", id)
                XCTAssertGreaterThan(nodes.count, 2, id)
                try await assertConsistent(harness, localCommands: 1)
                await harness.close()
            }
        }
    }

    func testTheMarkedTypeFollowsTheCaretAndCodeOffersNothing() async throws {
        let harness = try await makeHarness([
            paragraph("p", "Text"),
            BlockNoteBlock(node: "quote", props: [], runs: [InlineRun("Said", marks: [])], id: "q"),
            BlockNoteBlock(
                node: "codeBlock", props: [("language", .string("swift"))], runs: [InlineRun("let a", marks: [])],
                id: "c"),
        ])
        addTeardownBlock { await harness.close() }
        try caret(harness, "p", 1)
        XCTAssertEqual(harness.input.caretStyle?.itemID, "paragraph")
        try caret(harness, "q", 1)
        XCTAssertEqual(harness.input.caretStyle?.itemID, "quote")
        XCTAssertTrue(harness.input.canApplyStyle)
        try caret(harness, "c", 1)
        XCTAssertFalse(harness.input.canApplyStyle, "the engine converts no code block")
    }

    /// A code block holds plain text only: turning a line with a mention into one would drop the name.
    func testALineWithAChipIsNotOfferedCode() throws {
        let code = try XCTUnwrap(
            NativeInputCoordinator.slashItems.first { NativeInputCoordinator.slashType($0.action)?.node == "codeBlock" }
        )
        func style(hasChips: Bool) -> NativeInputCoordinator.CaretStyle {
            .init(itemID: "paragraph", isProse: true, isPlainRoot: true, isRoot: true, hasChips: hasChips)
        }
        XCTAssertFalse(style(hasChips: true).offers(code))
        XCTAssertTrue(style(hasChips: true).offers(try item("quote")), "the other types keep it")
        XCTAssertTrue(style(hasChips: false).offers(code))
    }

    // MARK: - Refusals

    func testTheMenuIsRefusedWithASelectionInATableCellReadOnlyAndWhileComposing() async throws {
        let harness = try await makeHarness([paragraph("p", "Text")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        let heading1 = try item("heading1")
        try caret(harness, "p", 0)
        XCTAssertTrue(canType(harness))

        // A selection converts nothing: no command takes several blocks at once.
        try caret(harness, "p", 0, length: 2)
        XCTAssertFalse(canType(harness))
        XCTAssertFalse(harness.input.applyStyleItem(heading1))

        try caret(harness, "p", 0)
        harness.view.isEditable = false
        XCTAssertFalse(canType(harness), "read-only")
        XCTAssertFalse(harness.input.applyStyleItem(heading1))
        harness.view.isEditable = true

        // A table cell's coordinator, which makes Escape leave the cell.
        harness.input.tableMove = { _ in true }
        XCTAssertFalse(canType(harness), "no menu in a table cell")
        XCTAssertFalse(harness.input.applyStyleItem(heading1))
        harness.input.tableMove = nil

        // Marked text: UIKit owns the storage until it commits.
        try caret(harness, "p", 0)
        harness.view.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        await harness.settle()
        XCTAssertNotNil(harness.view.markedTextRange)
        XCTAssertFalse(canType(harness), "mid-composition")
        XCTAssertFalse(harness.input.applyStyleItem(heading1))

        harness.view.unmarkText()
        await harness.settle()
        XCTAssertEqual(try block(session, "p").node, "paragraph", "nothing converted")
        XCTAssertEqual(harness.log.commands.count, 1, "only the composition's own commit was written")
    }
}
