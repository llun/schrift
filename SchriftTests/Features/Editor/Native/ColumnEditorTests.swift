import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// PR12a: the native column editor over a durable replica. A column surface
/// (`NativeEditorSession.openColumn`) types into a web-authored group's
/// column through the document's own machinery (prediction, journal,
/// structure, marks, IME, undo), never shows the document a column's block,
/// refuses every move across a column's edge, and preserves everything it
/// does not edit.
@MainActor
final class ColumnEditorTests: NativeEditingTestCase {
    private var windows: [UIWindow] = []

    override func tearDown() async throws {
        for window in windows { window.isHidden = true }
        windows = []
        try await super.tearDown()
    }

    /// The column load gets room for a CI host busy with other jobs: a main-merge run once
    /// stalled the main thread for seconds with the TestFlight build alongside, and the same
    /// load takes about 0.1 s on a quiet machine.
    private let columnLoadTimeout: TimeInterval = 10

    /// A column by index that fails the test, rather than trapping, when the load timed out.
    private func column(
        _ index: Int, of model: ColumnEditorModel, file: StaticString = #filePath, line: UInt = #line
    ) throws -> NativeEditorSession {
        try XCTUnwrap(
            model.columns.indices.contains(index) ? model.columns[index] : nil,
            "column \(index) of \(model.columns.count)", file: file, line: line)
    }

    private func fixture(_ name: String) throws -> Data {
        let base64 =
            BlockNoteColumnCaptures.fixtures.first { $0.name == name }?.update
            ?? BlockNoteColumnCaptures.edits.first { $0.name == name }?.seed
        return try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(base64, name)))
    }

    /// Column `column` of the fixture's group "cl" in a typing harness, shown in a window.
    private func open(_ name: String = "two", column: String = "c1") async throws -> (Harness, NativeEditorSession) {
        let harness = try await makeHarness(state: try fixture(name))
        addTeardownBlock { await harness.close() }
        XCTAssertTrue(harness.session.canType, "a document with a familiar group types")
        let session = try await columnSession(harness, column)
        return (harness, session)
    }

    private func columnSession(_ harness: Harness, _ column: String) async throws -> NativeEditorSession {
        let session = try unwrapped(
            await harness.session.openColumn(group: "cl", column: column), "the column opens")
        addTeardownBlock { await session.close().value }
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.addSubview(session.textView)
        session.textView.frame = window.bounds
        window.isHidden = false
        windows.append(window)
        return session
    }

    private func xml(_ harness: Harness) async -> String {
        await harness.session.replicaDoc { YXMLString.fragment($0) } ?? ""
    }

    private static let columnIDs: Set<String> = ["a", "b", "b2", "c", "d", "1"]

    /// Whether the document surface was ever shown a column's block or a reset.
    private func sawColumnBlocks(_ log: PatchLog) -> Bool {
        log.patches.flatMap(\.changes).contains { change in
            switch change {
            case .text(let id, _), .props(let id, _), .replaceBlock(let id, _): Self.columnIDs.contains(id)
            case .remove(let ids): ids.contains(where: Self.columnIDs.contains)
            case .insert(_, let blocks): blocks.contains { Self.columnIDs.contains($0.id) }
            case .reset: true
            }
        }
    }

    // MARK: - Typing

    func testTypingInAColumnIsPredictedJournaledAndNeverShownToTheDocument() async throws {
        let (harness, column) = try await open()
        let documentLog = PatchLog(harness.session)
        XCTAssertEqual(column.surface.blocks.map(\.id), ["a", "b", "b2"])
        XCTAssertEqual(column.surface.blocks.map(\.depth), [0, 0, 1])
        XCTAssertTrue(column.textView.isEditable)
        setSelection(column, NSRange(location: try location(column, "a", 9), length: 0))
        for key in [" ", "I", "I"] { column.textView.insertText(key) }
        XCTAssertEqual(column.surface.blocks[0].runs.map(\.text).joined(), "Left text II", "shown at once")
        await column.settle()
        await harness.settle()
        XCTAssertEqual(harness.log.commands.count, 3, "one journaled command per key")
        XCTAssertTrue(harness.log.commands.allSatisfy { $0.blockID == "a" })
        XCTAssertFalse(sawColumnBlocks(documentLog), "the document never saw a column's block")
        XCTAssertFalse(
            documentLog.patches.flatMap(\.changes).contains {
                if case .replaceBlock("cl", _) = $0 { true } else { false }
            },
            "nor a group preview per key")
        // Closing the column refreshes the document's preview once.
        await column.close().value
        await harness.settle()
        guard case .columns(let lines, let count)? = try block(harness.session, "cl").preview else {
            return XCTFail("still a column preview")
        }
        XCTAssertEqual(count, 2)
        XCTAssertEqual(lines[0].first?.text, "Left text II")
        try await assertConsistent(harness, localCommands: 3)
        let expected = try XCTUnwrap(BlockNoteColumnCaptures.fixtures.first { $0.name == "two" }).xml
            .replacingOccurrences(of: ">Left text<", with: ">Left text II<")
        let written = await xml(harness)
        XCTAssertEqual(written, expected, "everything but the typed text is as the web wrote it")
    }

    func testReturnAndBackspaceStayInTheColumn() async throws {
        let (harness, column) = try await open()
        // Return at the end of the column's first block: a new block in the column.
        setSelection(column, NSRange(location: try location(column, "a", 9), length: 0))
        column.textView.insertText("\n")
        await column.settle()
        XCTAssertEqual(column.surface.blocks.count, 4)
        column.textView.insertText("x")
        await column.settle()
        await harness.settle()
        let newID = column.surface.blocks[1].id
        XCTAssertEqual(column.surface.blocks[1].runs.map(\.text).joined(), "x")
        var written = await xml(harness)
        XCTAssertTrue(
            written.contains(
                "<column id=\"c1\" width=\"1\"><blockcontainer id=\"a\"><paragraph backgroundColor=\"default\" textAlignment=\"left\" textColor=\"default\">Left text</paragraph></blockcontainer><blockcontainer id=\"\(newID)\"><paragraph backgroundColor=\"default\" textAlignment=\"left\" textColor=\"default\">x</paragraph></blockcontainer>"
            ), written)
        // Backspace at the new block's start joins it back.
        setSelection(column, NSRange(location: try location(column, newID, 0), length: 0))
        column.textView.deleteBackward()
        await column.settle()
        await harness.settle()
        XCTAssertEqual(column.surface.blocks.map(\.id), ["a", "b", "b2"])
        XCTAssertEqual(column.surface.blocks[0].runs.map(\.text).joined(), "Left textx")
        // Backspace at the column's first block moves it above the group, as the web does (PR12b).
        let commands = harness.log.commands.count
        setSelection(column, NSRange(location: try location(column, "a", 0), length: 0))
        column.textView.deleteBackward()
        await column.settle()
        await harness.settle()
        XCTAssertEqual(harness.log.commands.count, commands + 1)
        XCTAssertEqual(column.surface.blocks.map(\.id), ["b", "b2"], "it left the column")
        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["lead", "a", "cl", "tail"], "and is the document's")
        written = await xml(harness)
        XCTAssertTrue(written.contains("<columnlist id=\"cl\"><column id=\"c1\""), "the group is where it was")
        try await assertConsistent(harness, localCommands: commands + 1)
    }

    func testTabNestsInsideTheColumn() async throws {
        let (harness, column) = try await open("typeMiddle")
        setSelection(column, NSRange(location: try location(column, "b", 1), length: 0))
        column.textView.insertText("\t")
        await column.settle()
        await harness.settle()
        XCTAssertEqual(column.surface.blocks.map(\.depth), [0, 1])
        XCTAssertEqual(column.surface.blocks[1].parentID, "a")
        let capture = try XCTUnwrap(BlockNoteColumnCaptures.edits.first { $0.name == "tabNest" })
        let written = await xml(harness)
        XCTAssertEqual(written, capture.xml)
    }

    func testCompositionInAColumnCommitsOnce() async throws {
        let (harness, column) = try await open()
        let input = try XCTUnwrap(column.input)
        setSelection(column, NSRange(location: try location(column, "a", 4), length: 0))
        column.textView.setMarkedText("に", selectedRange: NSRange(location: 1, length: 0))
        column.textView.setMarkedText("日本", selectedRange: NSRange(location: 2, length: 0))
        XCTAssertTrue(input.composition.isActive)
        column.textView.unmarkText()
        await column.settle()
        await harness.settle()
        XCTAssertEqual(harness.log.commands.count, 1, "the commit is one command")
        XCTAssertEqual(column.surface.blocks[0].runs.map(\.text).joined(), "Left日本 text")
        let written = await xml(harness)
        XCTAssertTrue(written.contains(">Left日本 text<"), written)
    }

    func testUndoAndRedoInAColumn() async throws {
        let (harness, column) = try await open()
        let input = try XCTUnwrap(column.input)
        setSelection(column, NSRange(location: try location(column, "a", 9), length: 0))
        column.textView.insertText("s")
        await column.settle()
        let undone = await column.run { input.undo() }
        XCTAssertTrue(undone)
        XCTAssertEqual(column.surface.blocks[0].runs.map(\.text).joined(), "Left text")
        let redone = await column.run { input.redo() }
        XCTAssertTrue(redone)
        XCTAssertEqual(column.surface.blocks[0].runs.map(\.text).joined(), "Left texts")
        await harness.settle()
        let written = await xml(harness)
        XCTAssertTrue(written.contains(">Left texts<"))
    }

    func testColumnTextSurvivesRelaunchOffline() async throws {
        let (harness, column) = try await open()
        setSelection(column, NSRange(location: try location(column, "b2", 6), length: 0))
        column.textView.insertText("!")
        await column.settle()
        await column.close().value
        await harness.session.close().value
        let restored = try unwrapped(
            await NativeEditorSession.restore(store: harness.store, scope: harness.scope), "restored")
        addTeardownBlock { await restored.close().value }
        let reopened = try unwrapped(await restored.openColumn(group: "cl", column: "c1"))
        addTeardownBlock { await reopened.close().value }
        XCTAssertEqual(reopened.surface.blocks[2].runs.map(\.text).joined(), "nested!")
    }

    /// A save the coordinator cannot capture freezes the document's authoring;
    /// its columns share the journal, so they stop too.
    func testAFrozenDocumentFreezesItsColumns() async throws {
        let (harness, column) = try await open()
        harness.session.freezeAuthoring()
        setSelection(column, NSRange(location: try location(column, "a", 9), length: 0))
        column.textView.insertText("x")
        await column.settle()
        await harness.settle()
        XCTAssertTrue(harness.log.commands.isEmpty, "nothing more is journaled")
        let written = await xml(harness)
        XCTAssertTrue(written.contains(">Left text<"))
    }

    // MARK: - Peers

    /// A peer's update from the same seed: `body` edits the peer's copy of the group.
    private func peerUpdate(_ name: String, _ body: (YTransaction, YType) throws -> Void) throws -> Data {
        let peer = YDoc(clientID: 77, gc: true)
        defer { peer.destroy() }
        try peer.applyUpdate(YUpdateDecoder.decode(try fixture(name)))
        let before = YStateEncoder.encodeStateVector(peer)
        let root = try XCTUnwrap(peer.share[BlockNoteYjs.fragmentField])
        guard case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content
        else { throw XCTSkip("no root group") }
        let list = try XCTUnwrap(
            YBlockProjection.children(of: group, includeFormats: false).compactMap { item -> YType? in
                guard case .type(let type) = item.content, type.typeRef == .xmlElement(nodeName: "columnList") else {
                    return nil
                }
                return type
            }.first)
        try peer.transact { tx in try body(tx, list) }
        let vector = try YUpdateDecoder.decodeStateVector(before)
        return try YStateEncoder.encodeStateAsUpdate(
            peer, since: Dictionary(vector.map { ($0.client, $0.clock) }, uniquingKeysWith: { $1 }))
    }

    /// The text of block `path` (column, container) under `list`.
    private func text(_ list: YType, column: Int, block: Int) throws -> YType {
        var current = list
        for index in [column, block, 0, 0] {
            guard
                case .type(let child)? = YBlockProjection.children(of: current, includeFormats: false)[safe: index]?
                    .content
            else { throw XCTSkip("no such element") }
            current = child
        }
        return current
    }

    func testPeerEditsReachTheirColumnsAndNeverTheDocument() async throws {
        let (harness, first) = try await open()
        let second = try await columnSession(harness, "c2")
        let documentLog = PatchLog(harness.session)
        setSelection(first, NSRange(location: try location(first, "a", 9), length: 0))
        first.textView.insertText("!")
        let update = try peerUpdate("two") { _, list in
            try self.text(list, column: 0, block: 0).insert(0, "Dr ", nil)
            try self.text(list, column: 1, block: 0).insert(5, " side", nil)
        }
        try await harness.session.integrateServerState(update)
        await first.settle()
        await second.settle()
        await harness.settle()
        XCTAssertEqual(first.surface.blocks[0].runs.map(\.text).joined(), "Dr Left text!")
        XCTAssertEqual(second.surface.blocks[0].runs.map(\.text).joined(), "Right side")
        XCTAssertFalse(sawColumnBlocks(documentLog))
        XCTAssertTrue(first.input?.composition.pendingRecoveries.isEmpty ?? false)
    }

    func testAPeerAddingABlockToTheColumnInsertsItThere() async throws {
        let (harness, column) = try await open()
        let update = try peerUpdate("two") { tx, list in
            guard case .type(let c1)? = YBlockProjection.children(of: list, includeFormats: false).first?.content
            else { throw XCTSkip("no column") }
            let container = YType(typeRef: .xmlElement(nodeName: "blockContainer"))
            try YWrite.insertAfter(tx, into: c1, after: nil, [.type(container)])
            let paragraph = YType(typeRef: .xmlElement(nodeName: "paragraph"))
            try YWrite.insertAfter(tx, into: container, after: nil, [.type(paragraph)])
            let text = YType(typeRef: .xmlText)
            try YWrite.insertAfter(tx, into: paragraph, after: nil, [.type(text)])
            try text.insert(0, "peer", nil)
            try YWrite.mapSet(tx, on: container, key: "id", .any([.string("p1")]))
        }
        try await harness.session.integrateServerState(update)
        await column.settle()
        XCTAssertEqual(column.surface.blocks.map(\.id), ["p1", "a", "b", "b2"])
        XCTAssertEqual(column.surface.blocks[0].runs.map(\.text).joined(), "peer")
        // The document's shadow spells the peer's block in its column.
        let shadow = await harness.session.replicaDoc { NativeBlockProjection.markdownShadow($0) } ?? nil
        XCTAssertEqual(shadow?.hasPrefix("Before\n\npeer\n\nLeft text"), true, shadow ?? "nil")
    }

    // MARK: - The editor

    /// Every column is shown (PR12c: stacked or side by side); switching the
    /// active column moves first responder with it.
    func testSwitchingColumnsKeepsTheKeyboard() async throws {
        let harness = try await makeHarness(state: try fixture("two"))
        addTeardownBlock { await harness.close() }
        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        await model.load()
        addTeardownBlock { model.close() }
        XCTAssertEqual(model.columns.count, 2)
        XCTAssertEqual(model.group?.columns.map(\.id), ["c1", "c2"])
        let container = ColumnTextContainer(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        let window = try makeTestWindow()
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 600)
        window.addSubview(container)
        window.makeKeyAndVisible()
        windows.append(window)
        let views = model.columns.map(\.textView)
        guard views.count == 2 else { return XCTFail("both columns attached") }
        container.show(views, active: 0)
        container.layoutIfNeeded()
        XCTAssertTrue(views.allSatisfy { !$0.isHidden && $0.window != nil }, "both columns show")
        // Focus waits for the update that asked for it: taken inside one, it freezes the app on iPad.
        XCTAssertFalse(views[0].isFirstResponder, "focus is not taken during the update")
        await waitUntil { views[0].isFirstResponder }
        model.active = 1
        container.show(views, active: model.active)
        XCTAssertTrue(container.shown === views[1])
        XCTAssertFalse(views[1].isFirstResponder, "nor when switching")
        await waitUntil { views[1].isFirstResponder }
        XCTAssertFalse(views[0].isFirstResponder, "first responder moved with the column")
        model.active = 5
        XCTAssertEqual(model.active, 1, "no column past the group's")
        // Escape closes the editor and every column surface.
        var closed = false
        model.onClose = { closed = true }
        try column(1, of: model).input?.onExit?()
        XCTAssertTrue(closed)
        XCTAssertTrue(model.columns.isEmpty)
    }

    /// The screen's `.task` running again (a table editor's cover dismissed over
    /// it, here a remove and re-add) never attaches the columns twice: the
    /// presenter's model loads once.
    func testTheScreenAttachesEachColumnOnceWhenItReappears() async throws {
        let harness = try await makeHarness(state: try fixture("two"))
        addTeardownBlock { await harness.close() }
        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        addTeardownBlock { model.close() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let host = UIHostingController(
            rootView: ColumnEditorScreen(model: model, serverOrigin: "https://example.invalid")
                .environment(LocalizationStore(userDefaults: defaults)))
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        func columnViews() -> [UIView] {
            var found: [UIView] = []
            func walk(_ view: UIView) {
                if view.accessibilityIdentifier?.hasPrefix("nativeEditor.column.") == true { found.append(view) }
                view.subviews.forEach(walk)
            }
            walk(host.view)
            return found
        }
        await waitUntil(timeout: 5) {
            host.view.layoutIfNeeded()
            return model.isLoaded && columnViews().count == 2
        }
        XCTAssertEqual(columnViews().count, 2)
        let sessions = model.columns.map(ObjectIdentifier.init)
        host.view.removeFromSuperview()
        try await Task.sleep(for: .milliseconds(300))
        window.addSubview(host.view)
        for _ in 0..<10 {
            host.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(columnViews().count, 2, "one text view per column")
        XCTAssertEqual(model.columns.map(ObjectIdentifier.init), sessions, "the same surfaces")
        XCTAssertFalse(model.isClosed)
    }

    func testATableInAColumnOpensTheTableEditorAndTypes() async throws {
        let (harness, column) = try await open("table")
        XCTAssertEqual(column.surface.blocks.map(\.id), ["x", "tbl"])
        let table = try unwrapped(await column.openTable("tbl"), "the table in the column opens")
        addTeardownBlock { await table.close().value }
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.addSubview(table.textView)
        table.textView.frame = CGRect(x: 0, y: 0, width: 200, height: 100)
        window.isHidden = false
        windows.append(window)
        let ids = table.surface.blocks.map(\.id)
        guard ids.count == 4 else { return XCTFail("expected four table blocks, got \(ids)") }
        table.input?.showCell([ids[0]])
        setSelection(table, NSRange(location: try location(table, ids[0], 1), length: 0))
        table.textView.insertText("Z")
        await table.settle()
        await harness.settle()
        let written = await xml(harness)
        XCTAssertTrue(written.contains("<tableparagraph>AZ</tableparagraph>"), written)
        // Closing the table refreshes the column's card, not the document's.
        await table.close().value
        await column.settle()
        guard case .table(let cells, _, _)? = try block(column, "tbl").preview else {
            return XCTFail("the column shows the table's card")
        }
        XCTAssertEqual(cells[0][0], "AZ")
    }

    /// A column's own input asks for the link sheet the column screen binds, activating that
    /// column: its ⌘K and the Mac's Format > Link open it there, as they do over the document.
    func testCommandKInAColumnReachesTheLinkSheet() async throws {
        let harness = try await makeHarness(state: try fixture("two"))
        addTeardownBlock { await harness.close() }
        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        addTeardownBlock { model.close() }
        await model.load()
        await waitUntil(timeout: columnLoadTimeout) { model.isLoaded }
        XCTAssertEqual(model.columns.count, 2)
        let column = try self.column(0, of: model)
        let first = try XCTUnwrap(column.surface.blocks.first)
        setSelection(column, NSRange(location: try location(column, first.id, 0), length: 0))

        XCTAssertTrue(
            column.textView.canPerformAction(#selector(NativeTextView.nativeLink), withSender: nil),
            "a column's ⌘K has a link target")
        column.textView.perform(#selector(NativeTextView.nativeLink))
        XCTAssertEqual(model.linkTarget?.range.location, 0, "the sheet opens over the column")
    }

    func testAReaderShowsColumnsReadOnly() async throws {
        let reader = try await NativeEditorSession.inspect(state: try fixture("two"))
        let column = try unwrapped(await reader.openColumn(group: "cl", column: "c2"))
        XCTAssertEqual(column.surface.blocks.map(\.id), ["c", "d"])
        XCTAssertFalse(column.textView.isEditable)
        XCTAssertNil(column.input)
        let group = await reader.columnGroup("cl")
        XCTAssertEqual(group?.columns.count, 2)
    }

    /// A group of one column (the transient shape `fixLayoutBlocks` repairs on
    /// the web) is unfamiliar: preserved, not opened, and the document stays
    /// read-only.
    func testAnUnfamiliarGroupIsPreservedAndDoesNotOpen() async throws {
        let seed = YDoc(clientID: 5, gc: true)
        try seed.applyUpdate(YUpdateDecoder.decode(try fixture("two")))
        let root = try XCTUnwrap(seed.share[BlockNoteYjs.fragmentField])
        guard case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content,
            case .type(let list)? = YBlockProjection.children(of: group, includeFormats: false)[safe: 1]?.content
        else { return XCTFail("no group") }
        guard let second = YBlockProjection.children(of: list, includeFormats: false)[safe: 1] else {
            return XCTFail("no second column")
        }
        try seed.transact { tx in second.delete(tx) }
        let state = try YStateEncoder.encodeStateAsUpdate(seed)
        let xml = YXMLString.fragment(seed)
        seed.destroy()
        let harness = try await makeHarness(state: state)
        addTeardownBlock { await harness.close() }
        XCTAssertFalse(harness.session.canType)
        let column = await harness.session.openColumn(group: "cl", column: "c1")
        XCTAssertNil(column)
        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        await model.load()
        XCTAssertTrue(model.columns.isEmpty)
        let written = await self.xml(harness)
        XCTAssertEqual(written, xml, "preserved as written")
    }

    func testTheDocumentTypesAroundAGroup() async throws {
        let harness = try await makeHarness(state: try fixture("two"))
        addTeardownBlock { await harness.close() }
        XCTAssertTrue(harness.session.canType)
        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["lead", "cl", "tail"])
        setSelection(harness, NSRange(location: try location(harness.session, "lead", 6), length: 0))
        harness.view.insertText("!")
        await harness.settle()
        // Backspace at the start of the block after the group moves it into
        // the group's last column, as the web does (PR12b).
        setSelection(harness, NSRange(location: try location(harness.session, "tail", 0), length: 0))
        harness.view.deleteBackward()
        await harness.settle()
        try await assertConsistent(harness, localCommands: 2)
        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["lead", "cl"])
        let written = await xml(harness)
        XCTAssertTrue(written.contains(">Before!<"))
        XCTAssertTrue(
            written.hasSuffix(
                "<blockcontainer id=\"tail\"><paragraph backgroundColor=\"default\" textAlignment=\"left\" textColor=\"default\">After</paragraph></blockcontainer></column></columnlist></blockgroup>"
            ), written)
    }

    func testS5OpeningSourceFromNonActiveColumnActivatesThatColumn() async throws {
        let doc = YDoc(clientID: 7, gc: true)
        defer { doc.destroy() }
        try doc.transact(local: true) { tx in
            let root = doc.get(BlockNoteYjs.fragmentField)
            let group = YType(typeRef: .xmlElement(nodeName: "blockGroup"))
            try YWrite.insertAfter(tx, into: root, after: nil, [.type(group)])
            let list = YType(typeRef: .xmlElement(nodeName: "columnList"))
            try YWrite.insertAfter(tx, into: group, after: nil, [.type(list)])
            try YWrite.mapSet(tx, on: list, key: "id", .any([.string("cl")]))
            var prevCol: YItem?
            for (colID, blockID, isMath) in [("c1", "cp1", false), ("c2", "cp2", true)] {
                let col = YType(typeRef: .xmlElement(nodeName: "column"))
                prevCol = try YWrite.insertAfter(tx, into: list, after: prevCol, [.type(col)])
                try YWrite.mapSet(tx, on: col, key: "id", .any([.string(colID)]))
                try YWrite.mapSet(tx, on: col, key: "width", .any([.int(1)]))
                let container = YType(typeRef: .xmlElement(nodeName: "blockContainer"))
                try YWrite.insertAfter(tx, into: col, after: nil, [.type(container)])
                try YWrite.mapSet(tx, on: container, key: "id", .any([.string(blockID)]))
                let p = YType(typeRef: .xmlElement(nodeName: "paragraph"))
                try YWrite.insertAfter(tx, into: container, after: nil, [.type(p)])
                if isMath {
                    let math = YType(typeRef: .xmlElement(nodeName: NativeInlineObject.mathNodeName))
                    try YWrite.insertAfter(tx, into: p, after: nil, [.type(math)])
                    let mt = YType(typeRef: .xmlText)
                    try YWrite.insertAfter(tx, into: math, after: nil, [.type(mt)])
                    try mt.insert(0, "x", nil)
                } else {
                    let txt = YType(typeRef: .xmlText)
                    try YWrite.insertAfter(tx, into: p, after: nil, [.type(txt)])
                    try txt.insert(0, "Col 1", nil)
                }
            }
        }
        let state = try YStateEncoder.encodeStateAsUpdate(doc)
        let harness = try await makeHarness(state: state)
        addTeardownBlock { await harness.close() }

        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        addTeardownBlock { model.close() }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let host = UIHostingController(
            rootView: ColumnEditorScreen(model: model, serverOrigin: "https://example.invalid")
                .environment(LocalizationStore(userDefaults: defaults)))
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        await waitUntil(timeout: columnLoadTimeout) {
            host.view.layoutIfNeeded()
            return model.isLoaded
                && model.columns.count == 2
                && model.columns.allSatisfy { $0.textView.window != nil }
        }
        XCTAssertEqual(model.columns.count, 2)
        XCTAssertEqual(model.active, 0)

        let rightSession = try column(1, of: model)
        let req = NativeSourceRequest.inlineMath(blockID: "cp2", utf16Offset: 0)
        rightSession.textView.blockControls.onOpenSource?(req)
        XCTAssertEqual(model.active, 1)
        XCTAssertEqual(model.openSource, req)
        XCTAssertTrue(model.activeSession === rightSession)
    }

    // MARK: - PR13c2 Step 4: Column inline pickers

    @MainActor
    private final class PickerSourceBox {
        var canInsertPageLink = true
        var pageLinks: [Schrift.Document] = []
        var excludedDocumentID = UUID(uuidString: "00000000-0000-4000-8000-000000000099")!
        var recordedTitles: [(UUID, String)] = []
        var canMention = true
        var mentionState: NativeInlinePickerSource.MentionAccessState = .idle

        func makeSource() -> NativeInlinePickerSource {
            NativeInlinePickerSource(
                canInsertPageLink: { self.canInsertPageLink },
                pageLinkCandidates: { self.pageLinks },
                excludedDocumentID: excludedDocumentID,
                onRecordDocumentTitle: { id, title in
                    self.recordedTitles.append((id, title))
                },
                canMention: { self.canMention },
                mentionState: { self.mentionState },
                requestMentions: { _ in })
        }
    }

    private func makePickerDocument(id: UUID, title: String) -> Schrift.Document {
        Schrift.Document(
            id: id, title: title, excerpt: nil, abilities: DocumentAbilities(),
            linkReach: .restricted, linkRole: .reader, isFavorite: false,
            depth: 1, numchild: 0, path: "0001",
            createdAt: Date(timeIntervalSince1970: 1_000),
            updatedAt: Date(timeIntervalSince1970: 1_000),
            userRole: nil, creator: nil)
    }

    func testColumnInlinePickersInsertPageLinkSlashLinkAndMentionWithTitlePropagation() async throws {
        let roadID = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let notesID = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let ada = MentionCandidate(userID: "user-ada", fullName: "Ada Lovelace", shortName: "Ada", email: nil)
        let source = PickerSourceBox()
        source.pageLinks = [
            makePickerDocument(id: roadID, title: "Product Roadmap"),
            makePickerDocument(id: notesID, title: "Architecture Notes"),
        ]
        source.mentionState = .loaded([ada])

        let harness = try await makeHarness(state: try fixture("two"))
        addTeardownBlock { await harness.close() }

        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        model.inlinePickerSource = source.makeSource()
        addTeardownBlock { model.close() }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let loc = LocalizationStore(userDefaults: defaults)
        loc.language = .french
        let host = UIHostingController(
            rootView: ColumnEditorScreen(
                model: model, serverOrigin: "https://docs.example",
                inlinePickerSource: model.inlinePickerSource
            )
            .environment(loc))
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        await waitUntil(timeout: columnLoadTimeout) {
            host.view.layoutIfNeeded()
            return model.isLoaded
                && model.columns.count == 2
                && model.columns.allSatisfy { $0.textView.window != nil }
        }
        XCTAssertEqual(model.columns.count, 2)

        let col1 = try column(0, of: model)
        let input1 = try XCTUnwrap(col1.input)
        XCTAssertEqual(col1.textView.blockControls.labels.openLink, Strings_fr.table[.native_editor_open_link])
        XCTAssertTrue(input1.slashItems.contains { $0.action == .linkPage })

        // 1. `[[` page link in column 1 inserts interlink and propagates title to column 1, column 2, and parent document.
        setSelection(col1, NSRange(location: try location(col1, "a", 9), length: 0))
        XCTAssertTrue(input1.replace(range: col1.textView.selectedRange, with: " [[Road"))
        await col1.settle()
        guard case .pageLink(let pagePicker)? = input1.inlinePicker else {
            return XCTFail("expected [[ picker in column")
        }
        XCTAssertEqual(pagePicker.matches.map(\.id), [roadID])

        // Escape dismisses picker without closing ColumnEditorModel.
        let escapeCommand = try XCTUnwrap(
            col1.textView.keyCommands?.first { $0.input == UIKeyCommand.inputEscape && $0.modifierFlags == [] })
        col1.textView.perform(escapeCommand.action)
        XCTAssertNil(input1.inlinePicker)
        XCTAssertFalse(model.isClosed)

        // Retype `[[Road` and commit via Return.
        XCTAssertTrue(input1.replace(range: col1.textView.selectedRange, with: " [[Road"))
        await col1.settle()
        let committedPageLink = await col1.run { input1.commitHighlightedInlinePicker() }
        XCTAssertTrue(committedPageLink)
        XCTAssertNil(input1.inlinePicker)
        XCTAssertEqual(source.recordedTitles.map(\.0), [roadID])
        XCTAssertEqual(col1.surface.attachmentGeometry.documentTitles[roadID], "Product Roadmap")
        XCTAssertEqual(try column(1, of: model).surface.attachmentGeometry.documentTitles[roadID], "Product Roadmap")
        XCTAssertEqual(harness.session.surface.attachmentGeometry.documentTitles[roadID], "Product Roadmap")

        // 2. `@` mention in column 1 inserts userMentionInline.
        XCTAssertTrue(input1.replace(range: col1.textView.selectedRange, with: " @ada"))
        await col1.settle()
        guard case .mention(let mentionPicker)? = input1.inlinePicker else {
            return XCTFail("expected @ mention picker in column")
        }
        XCTAssertEqual(mentionPicker.matches.map(\.userID), ["user-ada"])
        let committedMention = await col1.run { input1.commitHighlightedInlinePicker() }
        XCTAssertTrue(committedMention)

        // 3. `/link` in column 2 inserts interlink cleanly without leaving `/link` or mentionSearchInline.
        model.active = 1
        let col2 = try column(1, of: model)
        let input2 = try XCTUnwrap(col2.input)
        setSelection(col2, NSRange(location: try location(col2, "c", 0), length: 0))
        XCTAssertTrue(input2.replace(range: NSRange(location: try location(col2, "c", 0), length: 10), with: "/link"))
        await col2.settle()
        XCTAssertEqual(input2.slashMenuQuery, "link")
        let appliedSlashLink = await col2.run { input2.applySlashItem(linkPageSlashItem) }
        XCTAssertTrue(appliedSlashLink)
        guard case .pageLink = input2.inlinePicker else {
            return XCTFail("expected slash page-link picker in column 2")
        }
        XCTAssertTrue(input2.replace(range: col2.textView.selectedRange, with: "arch"))
        await col2.settle()
        let committedSlashPageLink = await col2.run { input2.commitHighlightedInlinePicker() }
        XCTAssertTrue(committedSlashPageLink)
        XCTAssertEqual(harness.session.surface.attachmentGeometry.documentTitles[notesID], "Architecture Notes")

        await harness.settle()
        let xml = await self.xml(harness)
        XCTAssertFalse(xml.lowercased().contains("mentionsearchinline"))
        XCTAssertTrue(xml.contains(#"docId="\#(roadID.uuidString.lowercased())""#))
        XCTAssertTrue(xml.contains(#"userId="user-ada""#))
        XCTAssertTrue(xml.contains(#"docId="\#(notesID.uuidString.lowercased())""#))
        XCTAssertEqual(
            try block(col2, "c").runs,
            [
                InlineRun(
                    inlineObject: .interlink(
                        docID: notesID.uuidString.lowercased(), blockID: "", title: nil, disabled: false, trigger: "/"
                    ))
            ])
    }

    /// `ColumnEditorScreen` forwards `uploads.uploadingBlocks`, `waitingBlocks`,
    /// and `failedBlocks` to every column's `blockControls`, and `.insertMediaBatch`
    /// from a nested block inside a column walks up to depth 0 of that column.
    func testColumnEditorForwardsUploadStatesAndInsertsMediaBatchAtColumnRoot() async throws {
        let harness = try await makeHarness(state: try fixture("two"))
        addTeardownBlock { await harness.close() }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let storeSuite = "ColumnEditorUploadTests.\(UUID().uuidString)"
        let storeDefaults = try XCTUnwrap(UserDefaults(suiteName: storeSuite))
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
            UserDefaults(suiteName: storeSuite)?.removePersistentDomain(forName: storeSuite)
        }
        let scope = harness.scope
        let origin = scope.serverOrigin
        let client = DocsAPIClient(
            baseURL: URL(string: origin + "/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let attachments = PendingAttachmentStore(
            userDefaults: storeDefaults, directory: dir.appendingPathComponent("bytes"))
        let queue = DocumentSaveCoordinator(
            client: client, draftStore: signedInDraftStore(storeDefaults, serverOrigin: origin),
            replicaStore: ReplicaStore(directory: dir.appendingPathComponent("replicas")),
            contentCache: DocumentContentCacheStore(directory: dir.appendingPathComponent("cache")),
            createStore: PendingDocumentCreateStore(userDefaults: storeDefaults),
            attachmentStore: attachments, listCache: DocumentCacheStore(userDefaults: storeDefaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: storeDefaults), serverOrigin: origin,
            backgroundTasks: .noop, sleep: neverSleep)
        let uploads = NativeMediaUploads(scope: scope, queue: queue)

        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        addTeardownBlock { model.close() }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let loc = LocalizationStore(userDefaults: defaults)
        loc.language = .english
        let host = UIHostingController(
            rootView: ColumnEditorScreen(
                model: model, serverOrigin: origin, uploads: uploads
            )
            .environment(loc))
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        await waitUntil(timeout: columnLoadTimeout) {
            host.view.layoutIfNeeded()
            return model.isLoaded
                && model.columns.count == 2
                && model.columns.allSatisfy { $0.textView.window != nil }
        }
        XCTAssertEqual(model.columns.count, 2)

        let col1 = try column(0, of: model)
        // `.insertMediaBatch` targeting `b2` (depth 1 inside `b` in column 1) walks up to depth 0 in column 1.
        let input1 = try XCTUnwrap(col1.input)
        var inserted: [String]?
        let ok = await col1.run {
            input1.insertMediaBatch(nodes: ["image", "video"], at: "b2", placement: .replaceOrAfter) {
                inserted = $0
            }
        }
        XCTAssertTrue(ok)
        let ids = try XCTUnwrap(inserted)
        guard ids.count == 2 else { return XCTFail("expected two inserted blocks, got \(ids)") }
        XCTAssertEqual(col1.surface.blocks.map(\.node), ["paragraph", "bulletListItem", "paragraph", "image", "video"])
        XCTAssertEqual(col1.surface.blocks.dropFirst(3).map(\.id), ids)

        // Start a held upload on `ids[0]` and confirm `ColumnTextHost` forwards `uploadingBlocks` into the card.
        let slot = MediaBlock.Slot(node: "image", url: "")
        let gatedTask = uploads.start(
            .file { () async throws -> PreparedAttachmentFile? in
                try await Task.sleep(for: .seconds(30))
                return nil
            }, into: ids[0], slot: slot, in: col1)
        XCTAssertNotNil(gatedTask)
        addTeardownBlock { gatedTask?.cancel() }

        let uploadingLabel = try XCTUnwrap(Strings_en.table[.native_editor_media_uploading])
        func labels(in root: UIView) -> [String] {
            var out: [String] = []
            if let l = root as? UILabel, let text = l.text { out.append(text) }
            for sub in root.subviews { out.append(contentsOf: labels(in: sub)) }
            return out
        }
        await waitUntil {
            host.view.layoutIfNeeded()
            return col1.textView.blockControls.uploadingBlocks.contains(ids[0])
                && labels(in: col1.textView).contains(uploadingLabel)
        }
        XCTAssertTrue(col1.textView.blockControls.uploadingBlocks.contains(ids[0]))
        XCTAssertTrue(labels(in: col1.textView).contains(uploadingLabel))
    }

    /// A held upload inside a column mirrors determinate progress through `NativeBlockControls`'s
    /// observation loop into the realised card's `UIProgressView` and clears once committed.
    func testColumnEditorMirrorsUploadProgressIntoRealisedCard() async throws {
        let harness = try await makeHarness(state: try fixture("two"))
        addTeardownBlock { await harness.close() }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let storeSuite = "ColumnEditorProgressTests.\(UUID().uuidString)"
        let storeDefaults = try XCTUnwrap(UserDefaults(suiteName: storeSuite))
        let scope = harness.scope
        let owner = scope.ownerUserID
        SignedInUserStore(userDefaults: storeDefaults).remember(owner)
        var abilities = DocumentAbilities()
        abilities.update = true
        let doc = Document(
            id: scope.documentID, title: "Doc", excerpt: nil, abilities: abilities, linkReach: .restricted,
            linkRole: .reader, isFavorite: false, depth: 1, numchild: 0, path: "0001", createdAt: Date(),
            updatedAt: Date(), userRole: nil, creator: nil)
        DocumentCacheStore(userDefaults: storeDefaults).saveRecentDocuments([doc], fetchedFor: owner)
        addTeardownBlock {
            MockURLProtocol.reset()
            try? FileManager.default.removeItem(at: dir)
            UserDefaults(suiteName: storeSuite)?.removePersistentDomain(forName: storeSuite)
        }

        let uploadGate = MockURLProtocol.ResponseGate()
        let mediaPath =
            "/media/\(scope.documentID.uuidString.lowercased())/attachments/5f0f6a54-0b1d-4a8e-9f8c-3d2e1f0a9b8c.pdf"
        MockURLProtocol.stubHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if request.httpMethod == "POST", url.contains("attachment-upload") {
                return .init(
                    statusCode: 201, headers: [:],
                    body: Data(#"{"file": "/api/v1.0/documents/x/media-check/?key=k.pdf"}"#.utf8), error: nil,
                    releasedBy: uploadGate, uploadProgressSteps: [(sent: 55, total: 100)])
            }
            return .init(
                statusCode: 200, headers: [:],
                body: Data(#"{"status": "ready", "file": "\#(mediaPath)"}"#.utf8), error: nil)
        }

        let origin = scope.serverOrigin
        let client = DocsAPIClient(
            baseURL: URL(string: origin + "/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let attachments = PendingAttachmentStore(
            userDefaults: storeDefaults, directory: dir.appendingPathComponent("bytes"))
        let queue = DocumentSaveCoordinator(
            client: client, draftStore: PendingDraftStore(userDefaults: storeDefaults, serverOrigin: origin),
            replicaStore: harness.store,
            contentCache: DocumentContentCacheStore(directory: dir.appendingPathComponent("cache")),
            createStore: PendingDocumentCreateStore(userDefaults: storeDefaults),
            attachmentStore: attachments, listCache: DocumentCacheStore(userDefaults: storeDefaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: storeDefaults), serverOrigin: origin,
            mediaCheckMaxAttempts: 1, mediaCheckRetryInterval: .milliseconds(1),
            backgroundTasks: .noop, isOnline: { true }, sleep: neverSleep)
        let registry = NativeSessionRegistry()
        queue.nativeSessions = registry
        queue.nativeCommitAttempts = 5
        queue.nativeCommitInterval = .milliseconds(10)
        addTeardownBlock { await registry.closeAll().value }
        let uploads = NativeMediaUploads(scope: scope, queue: queue)

        let model = ColumnEditorModel(document: harness.session, groupID: "cl")
        addTeardownBlock { model.close() }

        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let loc = LocalizationStore(userDefaults: defaults)
        loc.language = .english
        let host = UIHostingController(
            rootView: ColumnEditorScreen(model: model, serverOrigin: origin, uploads: uploads).environment(loc))
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = host
        window.isHidden = false
        windows.append(window)
        await waitUntil(timeout: columnLoadTimeout) {
            host.view.layoutIfNeeded()
            return model.isLoaded && model.columns.count == 2 && model.columns.allSatisfy { $0.textView.window != nil }
        }

        let col1 = try column(0, of: model)
        let input1 = try XCTUnwrap(col1.input)
        var inserted: [String]?
        let ok = await col1.run {
            input1.insertMediaBatch(nodes: ["pdf"], at: "b2", placement: .replaceOrAfter) { inserted = $0 }
        }
        XCTAssertTrue(ok)
        let blockID = try XCTUnwrap(inserted?.first)

        let slot = MediaBlock.Slot(node: "pdf", url: "")
        await uploads.start(
            .file {
                PreparedAttachmentFile(
                    fileName: "notes.pdf", contentType: "application/pdf", data: Data("%PDF-1.4".utf8))
            },
            into: blockID, slot: slot, in: col1)?.value

        func realisedCard() -> NativeAttachmentView? {
            col1.textView.blockControls.visibleAttachmentViews.first { $0.content.blockID == blockID }
        }
        await waitUntil {
            host.view.layoutIfNeeded()
            return col1.textView.blockControls.uploadProgress[blockID] == 0.55
                && realisedCard()?.uploadProgressView?.isHidden == false
        }
        let card = try XCTUnwrap(realisedCard())
        XCTAssertEqual(try XCTUnwrap(card.uploadProgressView?.progress), 0.55, accuracy: 0.001)
        let expectedPercent = 0.55.formatted(.percent.precision(.fractionLength(0)))
        XCTAssertEqual(
            card.accessibilityValue, "\(col1.textView.blockControls.labels.mediaUploading), \(expectedPercent)")

        uploadGate.open()
        await waitUntil {
            host.view.layoutIfNeeded()
            return uploads.record(blockID) == nil && col1.textView.blockControls.uploadProgress[blockID] == nil
        }
        XCTAssertTrue(card.uploadProgressView?.isHidden ?? true)
    }
}

extension ColumnEditorTests {
    fileprivate func setSelection(_ session: NativeEditorSession, _ range: NSRange) {
        session.textView.selectedRange = range
        session.input?.textViewDidChangeSelection(session.textView)
    }
}

extension Array {
    fileprivate subscript(safe index: Int) -> Element? { indices.contains(index) ? self[index] : nil }
}
