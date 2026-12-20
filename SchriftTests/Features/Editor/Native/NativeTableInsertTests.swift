import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// B7: the slash menu's **Table** item. The engine writes the table the schema's own defaults and
/// the HTML paste path write — three columns, two rows, the first a header row — in place of the
/// emptied "/query" paragraph, and the existing table editor opens it. Every assertion reads the
/// replica, so the structure checked is the one that saves and syncs, not a rendering of it.
@MainActor
final class NativeTableInsertTests: NativeEditingTestCase {
    /// Types "/tab" and picks the Table item, as the slash menu does.
    private func applyTable(_ harness: Harness) async -> Bool {
        for character in ["/", "t", "a", "b"] { harness.view.insertText(character) }
        await harness.settle()
        XCTAssertEqual(harness.input.slashMenuQuery, "tab")
        return await harness.run { harness.input.applySlashItem(tableSlashItem) }
    }

    /// The document's tables as the replica holds them, by block id.
    private func tables(_ session: NativeEditorSession) async -> [String: TableGrid] {
        let read: [String: TableGrid]? = await session.replicaDoc { TableGrid.tables(in: $0) }
        return read ?? [:]
    }

    /// The table's own `textColor`, as the replica holds it.
    private func tableAttrs(_ session: NativeEditorSession, _ blockID: String) async -> [ProjectedProp] {
        let attrs: [ProjectedProp]? = await session.replicaDoc { doc -> [ProjectedProp] in
            guard let root = doc.share[BlockNoteYjs.fragmentField],
                case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content
            else { return [] }
            for item in YBlockProjection.children(of: group, includeFormats: false) {
                guard case .type(let container) = item.content, BlockIndex.blockID(of: container) == blockID,
                    case .type(let table)? = YBlockProjection.children(of: container, includeFormats: false)
                        .first?.content
                else { continue }
                return YBlockProjection.props(of: table) ?? []
            }
            return []
        }
        return attrs ?? []
    }

    func testTheSlashItemInsertsASmallTableWithAHeaderRow() async throws {
        let harness = try await makeHarness([paragraph("p", "Above"), paragraph("s", "")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        setSelection(harness, NSRange(location: try location(session, "s", 0), length: 0))

        let applied = await applyTable(harness)

        XCTAssertTrue(applied)
        XCTAssertEqual(session.surface.blocks.map(\.node), ["paragraph", "table", "paragraph"])
        let tableID = session.surface.blocks[1].id
        let grids = await tables(session)
        let grid = try XCTUnwrap(grids[tableID])
        XCTAssertTrue(grid.isFamiliar, "the table editor reads and edits it")
        XCTAssertEqual(grid.rows.count, 2, "two rows")
        XCTAssertEqual(grid.rows.map(\.count), [3, 3], "three columns")
        XCTAssertEqual(grid.rows[0].map(\.isHeader), [true, true, true], "the first row is a header")
        XCTAssertEqual(grid.rows[1].map(\.isHeader), [false, false, false])
        XCTAssertTrue(
            grid.rows.flatMap { $0 }.allSatisfy { $0.paragraphs.count == 1 && $0.paragraphs[0].runs.isEmpty },
            "every cell holds one empty paragraph")
        // The attributes the rest of the writer uses: the shape a reopened table keeps, not one
        // whose cells have lost BlockNote's colour and alignment defaults.
        let cells = grid.rows.flatMap { $0 }
        XCTAssertTrue(cells.allSatisfy { $0.string("backgroundColor") == "default" }, "the cell fill default")
        XCTAssertTrue(cells.allSatisfy { $0.string("textColor") == "default" }, "the cell text colour default")
        XCTAssertTrue(cells.allSatisfy { $0.string("textAlignment") == "left" }, "the cell alignment default")
        let attrs = await tableAttrs(session, tableID)
        let textColor = attrs.first { $0.key == "textColor" }?.value
        XCTAssertEqual(textColor, YAnyValue.string("default"), "the table's own text colour")
        // The existing table editor opens it: the shape it types into is the shape written here.
        let table = await session.openTable(tableID)
        XCTAssertNotNil(table, "the table editor opens the new table")
        if let table { await table.close().value }
        // The caret carries on below the table, as the web's insertion does.
        let trailingID = session.surface.blocks[2].id
        XCTAssertEqual(harness.view.selectedRange, NSRange(location: try location(session, trailingID, 0), length: 0))
        XCTAssertNil(harness.input.slashMenuQuery)
        try await assertConsistent(harness, localCommands: 5)
    }

    /// In place when the paragraph held nothing but the command: the block keeps its id, so the
    /// caret and any reading position are not left pointing at a paragraph that no longer exists.
    func testAReplaceKeepsTheBlocksIDAndUndoesAsOneStep() async throws {
        let harness = try await makeHarness([paragraph("s", "")])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        setSelection(harness, NSRange(location: try location(session, "s", 0), length: 0))

        let applied = await applyTable(harness)

        XCTAssertTrue(applied)
        XCTAssertEqual(session.surface.blocks.map(\.id).first, "s", "the emptied paragraph became the table")
        XCTAssertEqual(session.surface.blocks.map(\.node), ["table", "paragraph"])
        let grids = await tables(session)
        XCTAssertEqual(try XCTUnwrap(grids["s"]).rows.count, 2)

        let undone = await harness.run { harness.input.undo() }
        XCTAssertTrue(undone)
        XCTAssertEqual(session.surface.blocks.map(\.node), ["paragraph"])
        XCTAssertEqual(text(of: session.surface.blocks[0]), "/tab", "the query comes back with it")
        try await assertConsistent(harness, localCommands: 6)
    }

    /// A table is a root-only block with no shadow below the root, so a paragraph nested in a list
    /// item refuses it rather than writing a shape the projection cannot spell.
    func testATableIsRefusedInsideNestedContent() async throws {
        var parent = bullet("b", "Parent")
        parent.children = [paragraph("kid", "")]
        let harness = try await makeHarness([parent])
        addTeardownBlock { await harness.close() }
        let session = harness.session
        setSelection(harness, NSRange(location: try location(session, "kid", 0), length: 0))

        let applied = await applyTable(harness)

        XCTAssertFalse(applied)
        XCTAssertEqual(session.surface.blocks.map(\.node), ["bulletListItem", "paragraph"])
        try await assertConsistent(harness, localCommands: 4)
    }
}
