import XCTest

@testable import Schrift
@testable import SchriftCore

/// PR11c against the web: a CellSelection's copy writes BlockNote 0.56's
/// `text/html` and `text/plain`, and paste (HTML from the web or another app,
/// Schrift's own payload, plain text) into a CellSelection or at a caret,
/// `deleteCellSelection`, cut and merging a rectangle produce the web's XML
/// through the native engine (`BlockNoteTableClipboardCaptures`), with the
/// save shadow equal to the exporter's Markdown. Pasted content is untrusted.
final class BlockNoteTableClipboardOracleTests: XCTestCase {
    private typealias Captures = BlockNoteTableClipboardCaptures

    private func engine(_ seed: String) throws -> (YDoc, DocumentEngine) {
        let doc = YDoc(clientID: 2, gc: false)
        try doc.applyUpdate(
            YUpdateDecoder.decode(try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(Captures.seeds[seed])))))
        return (doc, DocumentEngine(doc: doc, surface: HeadlessSurface()))
    }

    /// The web's (row, cell index) as the slot its cell starts at.
    private func slot(_ engine: DocumentEngine, _ cell: Captures.Cell) throws -> TableSlot {
        let grid = try XCTUnwrap(engine.tableGrid("tbl"))
        let found = grid.rows[cell.row][cell.index]
        return TableSlot(row: found.row, column: found.column)
    }

    private func apply(_ engine: DocumentEngine, _ command: BlockNoteTableCommand) throws {
        try engine.applyStructural(
            NativeEditCommand(id: UUID(), baseRevision: engine.revision, blockID: "tbl", kind: .table(command)),
            persist: { _ in })
    }

    private func copy(_ seed: String, _ name: String) throws -> TableCopy {
        let capture = try XCTUnwrap(Captures.copies.first { $0.seed == seed && $0.name == name })
        let (doc, engine) = try engine(seed)
        defer { doc.destroy() }
        return try XCTUnwrap(
            engine.tableCopy("tbl", from: try slot(engine, capture.anchor), to: try slot(engine, capture.head)))
    }

    func testCopyWritesTheWebsHTMLAndMarkdown() throws {
        for capture in Captures.copies {
            let context = "\(capture.seed)/\(capture.name)"
            let copied = try copy(capture.seed, capture.name)
            XCTAssertEqual(copied.html, capture.html, context)
            XCTAssertEqual(copied.plain, capture.plain, context)
            XCTAssertNotNil(
                copied.payload.flatMap(TableClipboard.cells(payload:)), "\(context): the payload reads back")
        }
    }

    /// Each capture's cells as the native editor reads the pasteboard: the
    /// web's HTML, Schrift's own copy of the cells the web copied, or text.
    private func pasted(_ capture: Captures.Paste) throws -> [[TablePastedCell]] {
        if let html = capture.html { return try XCTUnwrap(TableClipboard.cells(html: html), capture.name) }
        if capture.webCopy != nil {
            // The web pasted its own `blocknote/html`; natively that is the payload.
            let source = capture.name == "ownCopyIntoOneCell" ? ("grid", "body2x2") : ("merged", "whole")
            let payload = try XCTUnwrap(try copy(source.0, source.1).payload)
            return try XCTUnwrap(TableClipboard.cells(payload: payload), capture.name)
        }
        return [[TableClipboard.cell(text: try XCTUnwrap(capture.plain))]]
    }

    /// The pastes the web garbles (see below): the slots' texts as intended.
    private static let intended: [String: [((Int, Int), String)]] = [
        "isolatesTopEdge": [((2, 0), "g"), ((2, 1), "x"), ((2, 2), "y"), ((1, 2), "f\ni")],
        "isolatesBottomEdge": [((0, 2), "x"), ((1, 2), "y"), ((2, 2), ""), ((2, 1), "h"), ((1, 0), "d\ne")],
    ]

    func testPasteWritesTheWebsXMLAndKeepsTheShadow() throws {
        for capture in Captures.pastes {
            let context = "\(capture.seed)/\(capture.name)"
            let (doc, engine) = try engine(capture.seed)
            defer { doc.destroy() }
            let anchor = try slot(engine, capture.anchor)
            let head = try capture.head.map { try slot(engine, $0) }
            try apply(engine, .paste(cells: try pasted(capture), anchor: anchor, head: head))
            if let expected = Self.intended[capture.name] {
                // prosemirror-tables 1.8.5's `isolateHorizontal` inserts the split
                // cell at a table-relative offset as a document position (no
                // `+ start`), so the web's result depends on where the table sits
                // and garbles the grid; the engine splits the cell as intended.
                let grid = try XCTUnwrap(engine.tableGrid("tbl"), context)
                XCTAssertEqual(grid.familiarity, .familiar, context)
                for (slot, text) in expected {
                    guard grid.slots.indices.contains(slot.0), grid.slots[slot.0].indices.contains(slot.1) else {
                        XCTFail("\(context): no slot \(slot) in \(grid.slots.count) × \(grid.columnCount)")
                        continue
                    }
                    let cell = grid.cell(grid.slots[slot.0][slot.1])
                    XCTAssertEqual(cell.runs.map(\.text).joined(), text, "\(context) \(slot)")
                }
                XCTAssertNotNil(NativeBlockProjection.markdownShadow(doc), "\(context): a shadow")
                continue
            }
            XCTAssertEqual(YXMLString.fragment(doc), capture.xml, context)
            XCTAssertEqual(NativeBlockProjection.markdownShadow(doc), capture.markdown, "\(context): the shadow")
            XCTAssertEqual(engine.tableGrid("tbl")?.familiarity, .familiar, context)
        }
    }

    func testClearCutAndMergeOfARectangleAreTheWebs() throws {
        let rectangles: [String: (Captures.Cell, Captures.Cell)] = [
            "delete2x2": ((1, 0), (2, 1)), "cut2x2": ((1, 0), (2, 1)), "merge2x2": ((1, 0), (2, 1)),
            "mergeColumn": ((0, 2), (2, 2)), "mergeAll": ((0, 0), (2, 1)), "deleteAcrossSpan": ((1, 1), (2, 0)),
        ]
        for capture in Captures.edits {
            let context = "\(capture.seed)/\(capture.name)"
            let (doc, engine) = try engine(capture.seed)
            defer { doc.destroy() }
            let rectangle = try XCTUnwrap(rectangles[capture.name], context)
            let from = try slot(engine, rectangle.0)
            let to = try slot(engine, rectangle.1)
            try apply(engine, capture.name.hasPrefix("merge") ? .merge(from: from, to: to) : .clear(from: from, to: to))
            XCTAssertEqual(YXMLString.fragment(doc), capture.xml, context)
            XCTAssertEqual(NativeBlockProjection.markdownShadow(doc), capture.markdown, "\(context): the shadow")
        }
    }

    // MARK: - Untrusted paste

    func testHostileHTMLIsBoundedAndNeverCells() {
        XCTAssertNil(TableClipboard.cells(html: "<p>not a table</p>"))
        XCTAssertNil(TableClipboard.cells(html: "text <table><tr><td>a</td></tr></table>"), "text beside the table")
        XCTAssertNil(
            TableClipboard.cells(html: "<table><tr><td>a</td></tr></table><table><tr><td>b</td></tr></table>"),
            "two tables")
        XCTAssertNil(TableClipboard.cells(html: "<table><tr><td colspan=\"5000\">a</td></tr></table>"), "a huge span")
        XCTAssertNil(
            TableClipboard.cells(html: "<table>" + String(repeating: "<tr><td>x</td></tr>", count: 1_001) + "</table>"),
            "past the bound")
        XCTAssertNil(
            TableClipboard.cells(
                html: "<table><tr><td>" + String(repeating: "<span>", count: 300) + "</td></tr></table>"),
            "too deep")
        XCTAssertNil(TableClipboard.cells(html: String(repeating: "x", count: TableClipboard.maxHTMLBytes + 1)))
        // Malformed markup still parses to something or nothing, never a trap.
        for html in [
            "<table", "<table><tr><td", "<<<>>>", "<table><tr><td>&#xFFFFFFFF;&#0;&bogus;</td></tr></table>",
            "<table><tr><td><a href='javascript:alert(1)'>x</a></td></tr></table>", "</td></tr></table>",
        ] {
            _ = TableClipboard.cells(html: html)
        }
        let cells = TableClipboard.cells(
            html: "<table><tr><td><a href=\"javascript:alert(1)\">x</a>&#0;&#xFFFFFFFF;</td></tr></table>")
        XCTAssertEqual(cells?.first?.first?.runs.first?.text.hasPrefix("x"), true)
        XCTAssertEqual(cells?.first?.first?.runs.first?.marks.count, 0, "an unsafe link loses its mark")
    }

    func testAHostilePayloadIsNotCells() throws {
        XCTAssertNil(TableClipboard.cells(payload: Data("not yjs".utf8)))
        // A valid payload of paragraphs is not cells.
        let payload = try BlockNoteSubtreePayload.encode([
            .element(
                "blockContainer", [("id", .string("a"))],
                [.element("paragraph", [], [.text([.run(InlineRun("hi"))])])])
        ])
        XCTAssertNil(TableClipboard.cells(payload: payload))
    }

    /// Review R3: a clip repeated over a selection is bounded as one paste
    /// is (`NativeClipboard`'s UTF-16 bound), never tiled into gigabytes.
    func testATiledPasteIsBoundedAsOnePaste() throws {
        let (doc, engine) = try engine("grid")
        defer { doc.destroy() }
        let before = YXMLString.fragment(doc)
        let long = TableClipboard.cell(text: String(repeating: "x", count: 60_000))
        let selection = (anchor: TableSlot(row: 1, column: 0), head: TableSlot(row: 2, column: 2))
        XCTAssertThrowsError(
            try apply(engine, .paste(cells: [[long]], anchor: selection.anchor, head: selection.head)),
            "six copies of 60,000 units")
        XCTAssertEqual(YXMLString.fragment(doc), before)
        XCTAssertTrue(TableClipboard.isTooLarge([[long]], repeated: 6))
        XCTAssertFalse(TableClipboard.isTooLarge([[long]], repeated: 1))
        try apply(engine, .paste(cells: [[long]], anchor: selection.anchor, head: selection.anchor))
        XCTAssertEqual(engine.tableGrid("tbl")?.familiarity, .familiar, "one copy is a paste like any other")
    }

    /// A paste that would grow the table past the bound is refused before
    /// anything is allocated or written.
    func testAPasteGrowingTheTablePastTheBoundIsRefused() throws {
        let (doc, engine) = try engine("grid")
        defer { doc.destroy() }
        let before = YXMLString.fragment(doc)
        let row = Array(repeating: TableClipboard.cell(text: "x"), count: 40)
        let cells = Array(repeating: row, count: 40)
        XCTAssertThrowsError(try apply(engine, .paste(cells: cells, anchor: TableSlot(row: 2, column: 2), head: nil)))
        XCTAssertEqual(YXMLString.fragment(doc), before)
    }

    func testTableHTMLPreservesLegacyColorSpanImpliedEndTagAndCRLFBehaviour() throws {
        // #13a: non-palette data-style-type colour values stay kept on the table clipboard path.
        let colorHTML =
            "<table><tr><td><span data-style-type=\"textColor\" data-value=\"hotpink\">X</span></td></tr></table>"
        let colorCells = try XCTUnwrap(TableClipboard.cells(html: colorHTML))
        let colorRun = try XCTUnwrap(colorCells[0][0].runs.first)
        XCTAssertEqual(colorRun.text, "X")
        XCTAssertEqual(colorRun.marks.map(\.key), ["textColor"])
        XCTAssertEqual(colorRun.marks.first.flatMap { NativeMark.colorName(from: $0.valueJSON) }, "hotpink")

        // #13b: block tags like <div> do not implicitly close <p> inside a table cell, so inline marks survive.
        let divInPCells = try XCTUnwrap(
            TableClipboard.cells(html: "<table><tr><td><p><b>A<div>B</div></b></p></td></tr></table>"))
        XCTAssertEqual(divInPCells[0][0].runs.map(\.text).joined(), "AB")
        XCTAssertTrue(
            divInPCells[0][0].runs.allSatisfy { $0.marks.contains { $0.key == "bold" } },
            "inline bold must survive across <div> inside <p> on the table clipboard path")

        // #13c: a second <li> does not implicitly close the first on the table clipboard path.
        let unclosedLICells = try XCTUnwrap(
            TableClipboard.cells(html: "<table><tr><td><ul><li><b>A<li>B</b></ul></td></tr></table>"))
        XCTAssertEqual(unclosedLICells[0][0].runs.map(\.text).joined(), "AB")
        XCTAssertTrue(
            unclosedLICells[0][0].runs.allSatisfy { $0.marks.contains { $0.key == "bold" } },
            "inline bold must survive across an unclosed <li> on the table clipboard path")

        // #7: CRLF around and inside a pasted table collapses like LF.
        let crlfCells = try XCTUnwrap(
            TableClipboard.cells(html: "<html><body>\r\n<table><tr><td>A\r\nB</td></tr></table>\r\n</body></html>"))
        XCTAssertEqual(crlfCells[0][0].runs.map(\.text).joined(), "A B")
    }
}
