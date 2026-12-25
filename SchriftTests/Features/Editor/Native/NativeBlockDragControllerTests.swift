import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// Unit and coordinator tests for `NativeBlockDragController` and its pure
/// slot/depth, auto-scroll, handle-visibility, and announcement helpers.
@MainActor
final class NativeBlockDragControllerTests: NativeEditingTestCase {
    private var windows: [UIWindow] = []

    override func tearDown() async throws {
        for window in windows { window.isHidden = true }
        windows = []
        try await super.tearDown()
    }

    private func mount(_ textView: NativeTextView, size: CGSize = CGSize(width: 390, height: 600)) throws -> UIWindow {
        let window = try makeTestWindow(frame: CGRect(origin: .zero, size: size))
        window.addSubview(textView)
        textView.frame = window.bounds
        window.isHidden = false
        textView.layoutIfNeeded()
        windows.append(window)
        return window
    }

    private func snap(
        _ id: String,
        node: String = "paragraph",
        text: String? = nil,
        depth: Int = 0,
        parentID: String? = nil,
        props: [ProjectedProp] = [],
        preview: NativeBlockPreview? = nil,
        isOpaque: Bool = false,
        isLocked: Bool = false
    ) -> BlockSnapshot {
        var snapshot = BlockSnapshot(
            id: id,
            node: node,
            props: props,
            runs: (text ?? id).isEmpty ? [] : [InlineRun(text ?? id)],
            isOpaque: isOpaque,
            depth: depth,
            parentID: parentID)
        snapshot.preview = preview
        snapshot.isLocked = isLocked
        return snapshot
    }

    private func toggle(_ id: String, _ text: String, children: [BlockNoteBlock] = []) -> BlockNoteBlock {
        BlockNoteBlock(
            node: "toggleListItem", props: Self.paragraphProps, runs: [InlineRun(text)], id: id, children: children)
    }

    private func check(_ id: String, _ text: String, checked: Bool = false) -> BlockNoteBlock {
        BlockNoteBlock(
            node: "checkListItem", props: Self.paragraphProps + [("checked", .bool(checked))],
            runs: [InlineRun(text)], id: id)
    }

    private func tableDoc() throws -> Data {
        let doc = YDoc(clientID: 1, gc: true)
        defer { doc.destroy() }
        let base = BlockNoteYjs.encode([paragraph("p1", "First"), paragraph("p2", "Second")], clientID: 1)
        try doc.applyUpdate(YUpdateDecoder.decode(base))
        let root = try XCTUnwrap(doc.share[BlockNoteYjs.fragmentField])
        guard case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content else {
            XCTFail("missing root group")
            return base
        }
        try doc.transact { tx in
            let container = YType(typeRef: .xmlElement(nodeName: "blockContainer"))
            _ = try YWrite.insertAfter(tx, into: group, after: nil, [.type(container)])
            try YWrite.mapSet(tx, on: container, key: "id", .any([.string("tbl")]))
            let table = YType(typeRef: .xmlElement(nodeName: "table"))
            _ = try YWrite.insertAfter(tx, into: container, after: nil, [.type(table)])
            try YWrite.mapSet(tx, on: table, key: "textColor", .any([.string("default")]))
            let row = YType(typeRef: .xmlElement(nodeName: "tableRow"))
            _ = try YWrite.insertAfter(tx, into: table, after: nil, [.type(row)])
            let cell = YType(typeRef: .xmlElement(nodeName: "tableCell"))
            _ = try YWrite.insertAfter(tx, into: row, after: nil, [.type(cell)])
            for (k, v) in [
                ("backgroundColor", YAnyValue.string("default")), ("colspan", .int(1)), ("rowspan", .int(1)),
                ("textAlignment", .string("left")), ("textColor", .string("default")),
            ] {
                try YWrite.mapSet(tx, on: cell, key: k, .any([v]))
            }
            let para = YType(typeRef: .xmlElement(nodeName: "tableParagraph"))
            _ = try YWrite.insertAfter(tx, into: cell, after: nil, [.type(para)])
            let xmlText = YType(typeRef: .xmlText)
            _ = try YWrite.insertAfter(tx, into: para, after: nil, [.type(xmlText)])
            try xmlText.insert(0, "Cell", nil)
        }
        return try YStateEncoder.encodeStateAsUpdate(doc)
    }

    private func columnDoc() throws -> Data {
        let doc = YDoc(clientID: 1, gc: true)
        defer { doc.destroy() }
        let base = BlockNoteYjs.encode([paragraph("p1", "Top"), paragraph("p2", "Bottom")], clientID: 1)
        try doc.applyUpdate(YUpdateDecoder.decode(base))
        let root = try XCTUnwrap(doc.share[BlockNoteYjs.fragmentField])
        guard case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content else {
            XCTFail("missing root group")
            return base
        }
        try doc.transact { tx in
            let cl = YType(typeRef: .xmlElement(nodeName: "columnList"))
            _ = try YWrite.insertAfter(tx, into: group, after: nil, [.type(cl)])
            try YWrite.mapSet(tx, on: cl, key: "id", .any([.string("cl")]))
            var lastCol: YItem?
            for (colID, items) in [
                ("col-1", [("c1-a", "Alpha"), ("c1-b", "Beta"), ("c1-c", "Gamma")]),
                ("col-2", [("c2-a", "Other")]),
            ] {
                let col = YType(typeRef: .xmlElement(nodeName: "column"))
                lastCol = try YWrite.insertAfter(tx, into: cl, after: lastCol, [.type(col)])
                try YWrite.mapSet(tx, on: col, key: "id", .any([.string(colID)]))
                try YWrite.mapSet(tx, on: col, key: "width", .any([.int(1)]))
                var lastBlock: YItem?
                for (id, text) in items {
                    let container = YType(typeRef: .xmlElement(nodeName: "blockContainer"))
                    lastBlock = try YWrite.insertAfter(tx, into: col, after: lastBlock, [.type(container)])
                    try YWrite.mapSet(tx, on: container, key: "id", .any([.string(id)]))
                    let para = YType(typeRef: .xmlElement(nodeName: "paragraph"))
                    _ = try YWrite.insertAfter(tx, into: container, after: nil, [.type(para)])
                    for (k, v) in Self.paragraphProps { try YWrite.mapSet(tx, on: para, key: k, .any([v])) }
                    let xmlText = YType(typeRef: .xmlText)
                    _ = try YWrite.insertAfter(tx, into: para, after: nil, [.type(xmlText)])
                    try xmlText.insert(0, text, nil)
                }
            }
        }
        return try YStateEncoder.encodeStateAsUpdate(doc)
    }

    private func blockCenterWindowPoint(
        in textView: NativeTextView, surface: NativeTextSurface, blockID: String
    ) throws -> CGPoint {
        let pos = try XCTUnwrap(surface.rangeIndex.position(for: blockID))
        let layout = try XCTUnwrap(textView.textLayoutManager)
        let content = try XCTUnwrap(layout.textContentManager)
        layout.textViewportLayoutController.layoutViewport()
        let rect = try XCTUnwrap(
            NativeDropLayoutHelper.fragmentFrame(
                forBlockAt: pos, entries: surface.rangeIndex.entries, contentManager: content,
                layoutManager: layout, docStart: content.documentRange.location))
        let local = CGPoint(x: textView.textContainerInset.left + 20, y: textView.textContainerInset.top + rect.midY)
        return textView.convert(local, to: nil)
    }

    // MARK: - Pure Slot & Depth Resolution

    func testSlotResolverMapsTouchYAndHorizontalOffsetToSnappedDepth() {
        let blocks = [
            snap("a", node: "bulletListItem"),
            snap("b", node: "paragraph"),
            snap("c", node: "paragraph"),
        ]
        let frames = [
            NativeVisibleBlockFrame(index: 0, frame: CGRect(x: 16, y: 16, width: 358, height: 24)),
            NativeVisibleBlockFrame(index: 1, frame: CGRect(x: 16, y: 48, width: 358, height: 24)),
            NativeVisibleBlockFrame(index: 2, frame: CGRect(x: 16, y: 80, width: 358, height: 24)),
        ]

        // Dragging "c" above "a" -> before "a" at depth 0, even if dragged right.
        let top = NativeBlockDragSlotResolver.resolve(
            draggedBlockID: "c", blocks: blocks, visibleFrames: frames,
            touchY: 20, horizontalOffset: 64, indentStep: 32)
        XCTAssertEqual(top?.dropTarget, NativeBlockDropTarget(destination: .before("a"), depth: 0))
        XCTAssertEqual(top?.indicatorY, 16)

        // Dragging "c" between "a" and "b" with no horizontal slide -> sibling after "a" at depth 0.
        let betweenFlat = NativeBlockDragSlotResolver.resolve(
            draggedBlockID: "c", blocks: blocks, visibleFrames: frames,
            touchY: 44, horizontalOffset: 8, indentStep: 32)
        XCTAssertEqual(betweenFlat?.dropTarget, NativeBlockDropTarget(destination: .after("a"), depth: 0))

        // Sliding right >= 1 step (+32 pt) nests "c" as firstChild of "a" at depth 1.
        let betweenNested = NativeBlockDragSlotResolver.resolve(
            draggedBlockID: "c", blocks: blocks, visibleFrames: frames,
            touchY: 44, horizontalOffset: 36, indentStep: 32)
        XCTAssertEqual(betweenNested?.dropTarget, NativeBlockDropTarget(destination: .firstChild(of: "a"), depth: 1))

        // Dragging "b" straight right in-place nests it under "a".
        let inPlaceNest = NativeBlockDragSlotResolver.resolve(
            draggedBlockID: "b", blocks: blocks, visibleFrames: frames,
            touchY: 60, horizontalOffset: 32, indentStep: 32)
        XCTAssertEqual(inPlaceNest?.dropTarget, NativeBlockDropTarget(destination: .firstChild(of: "a"), depth: 1))
        XCTAssertNotNil(inPlaceNest)
        if let inPlaceNest {
            XCTAssertGreaterThanOrEqual(inPlaceNest.indicatorY, 40)
            XCTAssertLessThan(inPlaceNest.indicatorY, 48)
        }

        // Dragging "b" straight without moving horizontally is a no-op -> nil.
        let noOp = NativeBlockDragSlotResolver.resolve(
            draggedBlockID: "b", blocks: blocks, visibleFrames: frames,
            touchY: 60, horizontalOffset: 0, indentStep: 32)
        XCTAssertNil(noOp)

        // RTL mirrors horizontal drag direction: sliding left (-32 pt) nests.
        let rtlNest = NativeBlockDragSlotResolver.resolve(
            draggedBlockID: "b", blocks: blocks, visibleFrames: frames,
            touchY: 60, horizontalOffset: -32, indentStep: 32, isRTL: true)
        XCTAssertEqual(rtlNest?.dropTarget, NativeBlockDropTarget(destination: .firstChild(of: "a"), depth: 1))
    }

    func testSlotResolverSkipsDraggedSubtreeFoldedChildrenAndClampsRootOnlyCards() {
        let blocks = [
            snap("t", node: "toggleListItem", depth: 0),
            snap("h1", node: "paragraph", depth: 1, parentID: "t"),
            snap("h2", node: "paragraph", depth: 1, parentID: "t"),
            snap("tbl", node: "table", depth: 0),
            snap("p", node: "paragraph", depth: 0),
        ]
        // Toggle "t" is collapsed: only indices 0, 3, 4 are visible.
        let hidden = [false, true, true, false, false]
        let frames = [
            NativeVisibleBlockFrame(index: 0, frame: CGRect(x: 16, y: 16, width: 358, height: 24)),
            NativeVisibleBlockFrame(index: 3, frame: CGRect(x: 16, y: 48, width: 358, height: 60)),
            NativeVisibleBlockFrame(index: 4, frame: CGRect(x: 16, y: 116, width: 358, height: 24)),
        ]

        // Dropping "p" right after collapsed toggle "t" while sliding right stays at depth 0 after "t".
        let afterFolded = NativeBlockDragSlotResolver.resolve(
            draggedBlockID: "p", blocks: blocks, expanded: [], hidden: hidden,
            visibleFrames: frames, touchY: 44, horizontalOffset: 64, indentStep: 32)
        XCTAssertEqual(afterFolded?.dropTarget, NativeBlockDropTarget(destination: .after("t"), depth: 0))

        // Dragging table "tbl" below "p" while sliding right stays clamped to depth 0.
        let tableAfterP = NativeBlockDragSlotResolver.resolve(
            draggedBlockID: "tbl", blocks: blocks, expanded: [], hidden: hidden,
            visibleFrames: frames, touchY: 140, horizontalOffset: 64, indentStep: 32)
        XCTAssertEqual(tableAfterP?.dropTarget, NativeBlockDropTarget(destination: .after("p"), depth: 0))
    }

    // MARK: - Pure Auto-Scroll Edge Detection

    func testAutoScrollVelocityRampsInEdgeZonesAndIsZeroInCenter() {
        let minY: CGFloat = 0
        let maxY: CGFloat = 600
        let threshold: CGFloat = 56

        // Center of viewport -> 0.
        XCTAssertEqual(
            NativeBlockDragAutoScroll.velocity(touchY: 300, visibleMinY: minY, visibleMaxY: maxY), 0)
        // Exactly on edge-zone boundaries -> 0.
        XCTAssertEqual(
            NativeBlockDragAutoScroll.velocity(touchY: threshold, visibleMinY: minY, visibleMaxY: maxY), 0)
        XCTAssertEqual(
            NativeBlockDragAutoScroll.velocity(touchY: maxY - threshold, visibleMinY: minY, visibleMaxY: maxY), 0)

        // Top zone scrolls upward (negative) and accelerates closer to the top edge.
        let topGentle = NativeBlockDragAutoScroll.velocity(touchY: 40, visibleMinY: minY, visibleMaxY: maxY)
        let topFast = NativeBlockDragAutoScroll.velocity(touchY: 4, visibleMinY: minY, visibleMaxY: maxY)
        XCTAssertLessThan(topGentle, 0)
        XCTAssertLessThan(topFast, topGentle)

        // Bottom zone scrolls downward (positive) and accelerates closer to the bottom edge.
        let bottomGentle = NativeBlockDragAutoScroll.velocity(touchY: 560, visibleMinY: minY, visibleMaxY: maxY)
        let bottomFast = NativeBlockDragAutoScroll.velocity(touchY: 596, visibleMinY: minY, visibleMaxY: maxY)
        XCTAssertGreaterThan(bottomGentle, 0)
        XCTAssertGreaterThan(bottomFast, bottomGentle)

        // Tiny viewport shrinks zones to height / 3 so the center stays quiet.
        XCTAssertEqual(
            NativeBlockDragAutoScroll.velocity(touchY: 45, visibleMinY: 0, visibleMaxY: 90), 0)
    }

    // MARK: - Pure Handle Visibility & Card Eligibility

    func testHandlePolicyRespectsEditabilityLockedOpaqueAndHoverPriority() {
        let blocks = [
            snap("normal", node: "paragraph"),
            snap("locked", node: "paragraph", isLocked: true),
            snap("opaque", node: "unknownBlock", isOpaque: true),
            snap("other", node: "paragraph"),
        ]

        // Editable + draggable caret block -> shows handle on caret block.
        XCTAssertEqual(
            NativeBlockDragHandlePolicy.targetBlockID(
                isEditable: true, canReorder: true, isDragging: false,
                hoveredBlockID: nil, caretBlockID: "normal", blocks: blocks),
            "normal")

        // Reading mode (not editable) or cannot reorder -> nil.
        XCTAssertNil(
            NativeBlockDragHandlePolicy.targetBlockID(
                isEditable: false, canReorder: true, isDragging: false,
                hoveredBlockID: nil, caretBlockID: "normal", blocks: blocks))
        XCTAssertNil(
            NativeBlockDragHandlePolicy.targetBlockID(
                isEditable: true, canReorder: false, isDragging: false,
                hoveredBlockID: nil, caretBlockID: "normal", blocks: blocks))

        // Locked or opaque caret block -> nil.
        XCTAssertNil(
            NativeBlockDragHandlePolicy.targetBlockID(
                isEditable: true, canReorder: true, isDragging: false,
                hoveredBlockID: nil, caretBlockID: "locked", blocks: blocks))
        XCTAssertNil(
            NativeBlockDragHandlePolicy.targetBlockID(
                isEditable: true, canReorder: true, isDragging: false,
                hoveredBlockID: nil, caretBlockID: "opaque", blocks: blocks))

        // Pointer hover takes precedence over caret; hovering locked/opaque hides handle.
        XCTAssertEqual(
            NativeBlockDragHandlePolicy.targetBlockID(
                isEditable: true, canReorder: true, isDragging: false,
                hoveredBlockID: "other", caretBlockID: "normal", blocks: blocks),
            "other")
        XCTAssertNil(
            NativeBlockDragHandlePolicy.targetBlockID(
                isEditable: true, canReorder: true, isDragging: false,
                hoveredBlockID: "locked", caretBlockID: "normal", blocks: blocks))

        // Active drag hides the handle.
        XCTAssertNil(
            NativeBlockDragHandlePolicy.targetBlockID(
                isEditable: true, canReorder: true, isDragging: true,
                hoveredBlockID: nil, caretBlockID: "normal", blocks: blocks))

        // Long-press card nodes vs prose nodes.
        for card in ["image", "file", "video", "audio", "pdf", "divider", "table", "columnList"] {
            XCTAssertTrue(NativeBlockDragHandlePolicy.isLongPressDraggableCard(node: card), card)
        }
        for prose in [
            "paragraph", "heading", "bulletListItem", "numberedListItem", "checkListItem", "quote", "codeBlock",
        ] {
            XCTAssertFalse(NativeBlockDragHandlePolicy.isLongPressDraggableCard(node: prose), prose)
        }
    }

    // MARK: - Pure VoiceOver Announcement Text

    func testAnnouncementTextCoversAllDestinationsAndSummaries() {
        let labels = NativeEditorLabels()
        let longText = String(repeating: "a", count: 60)
        let blocks = [
            snap("first", node: "paragraph", text: "Intro paragraph"),
            snap("emptyDiv", node: "divider", text: ""),
            snap("tbl", node: "table", text: "", preview: .table(cells: [["A"]], rowCount: 2, columnCount: 3)),
            snap("long", node: "paragraph", text: longText),
        ]

        XCTAssertEqual(
            NativeBlockDragAnnouncement.message(for: .before("first"), in: blocks, labels: labels),
            "Moved to top")
        XCTAssertEqual(
            NativeBlockDragAnnouncement.message(for: .before("emptyDiv"), in: blocks, labels: labels),
            "Moved before Divider")
        XCTAssertEqual(
            NativeBlockDragAnnouncement.message(for: .after("tbl"), in: blocks, labels: labels),
            "Moved after Table, 2 by 3")
        XCTAssertEqual(
            NativeBlockDragAnnouncement.message(for: .firstChild(of: "first"), in: blocks, labels: labels),
            "Moved inside Intro paragraph")

        let truncated = NativeBlockDragAnnouncement.message(for: .after("long"), in: blocks, labels: labels)
        XCTAssertTrue(truncated.hasPrefix("Moved after "))
        XCTAssertTrue(truncated.hasSuffix("…"))
        XCTAssertLessThan(truncated.count, 60)

        // Settled mode (`movedBlockID` provided) checks whether the moved block actually landed first.
        let movedFirst = [snap("moved", text: "Moved"), snap("first", text: "Intro paragraph")]
        XCTAssertEqual(
            NativeBlockDragAnnouncement.message(
                for: .before("first"), movedBlockID: "moved", in: movedFirst, labels: labels),
            "Moved to top")
        let movedSecond = [
            snap("inserted", text: "New top"), snap("moved", text: "Moved"), snap("first", text: "Intro paragraph"),
        ]
        XCTAssertEqual(
            NativeBlockDragAnnouncement.message(
                for: .before("first"), movedBlockID: "moved", in: movedSecond, labels: labels),
            "Moved before Intro paragraph")
    }

    // MARK: - Coordinator & Real NativeTextView Integration

    func testProgrammaticDragMovesBlockFiresHapticsPostsAnnouncementAndUndoesInOneStep() async throws {
        let harness = try await makeHarness([
            paragraph("p1", "First paragraph"),
            paragraph("p2", "Second paragraph"),
            paragraph("p3", "Third paragraph"),
        ])
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView)
        let drag = try XCTUnwrap(harness.session.textView.blockDragController)
        let spy = SpyDragHaptics()
        drag.haptics = spy
        var announcements: [String] = []
        drag.postAnnouncement = { announcements.append($0) }

        // Handle is shown beside the caret's block.
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        harness.session.textView.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)
        XCTAssertEqual(drag.handleBlockID, "p1")

        let startPt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p1")
        let targetPt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p3")

        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: startPt))
        XCTAssertTrue(drag.isDragging)
        XCTAssertFalse(drag.isHandleVisible, "handle hides while dragging")
        XCTAssertEqual(spy.lifts, 1)

        // Drag below p2 (to just above p3's midpoint -> after p2).
        let belowP2 = CGPoint(x: startPt.x, y: targetPt.y - 4)
        drag.updateDrag(atWindowPoint: belowP2)
        XCTAssertTrue(drag.isDropLineVisible)
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p2"), depth: 0))
        XCTAssertGreaterThanOrEqual(spy.selectionTicks, 1)

        XCTAssertTrue(drag.endDrag())
        await harness.settle()

        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["p2", "p1", "p3"])
        XCTAssertEqual(spy.drops, 1)
        XCTAssertEqual(announcements, ["Moved after Second paragraph"])
        XCTAssertFalse(drag.isDragging)
        XCTAssertFalse(drag.isDropLineVisible)

        // One undo restores original order.
        XCTAssertTrue(harness.input.undo())
        await harness.settle()
        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["p1", "p2", "p3"])
    }

    func testHorizontalSlideRightNestsUnderListItemAndCancelRestoresWithoutMoving() async throws {
        let harness = try await makeHarness([
            bullet("b1", "Parent bullet"),
            paragraph("p1", "Child candidate"),
            paragraph("p2", "Trailing"),
        ])
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView)
        let drag = try XCTUnwrap(harness.session.textView.blockDragController)

        let p1Pt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p1")

        // First test cancel: drag right then cancel -> no Yjs mutation.
        let revisionBefore = harness.session.revision
        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Pt.x + 48, y: p1Pt.y))
        XCTAssertEqual(
            drag.currentCandidate?.dropTarget,
            NativeBlockDropTarget(destination: .firstChild(of: "b1"), depth: 1))
        drag.cancelDrag()
        await harness.settle()
        XCTAssertEqual(harness.session.revision, revisionBefore)
        XCTAssertEqual(harness.session.surface.blocks.map(\.depth), [0, 0, 0])

        // Now commit the horizontal slide right -> nests under b1 at depth 1.
        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Pt.x + 48, y: p1Pt.y))
        XCTAssertTrue(drag.endDrag())
        await harness.settle()
        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["b1", "p1", "p2"])
        XCTAssertEqual(harness.session.surface.blocks.map(\.depth), [0, 1, 0])
    }

    func testLockedBlockShowsNoHandleAndRefusesDrag() async throws {
        let lockedBlock = BlockNoteBlock(
            node: "paragraph",
            props: Self.paragraphProps + [("futureProp", .string("keep"))],
            runs: [InlineRun("Locked block")],
            id: "locked-1")
        let harness = try await makeHarness([paragraph("p1", "Editable"), lockedBlock])
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView)
        let drag = try XCTUnwrap(harness.session.textView.blockDragController)

        setSelection(harness, NSRange(location: try location(harness.session, "locked-1", 0), length: 0))
        harness.session.textView.layoutIfNeeded()
        XCTAssertFalse(drag.isHandleVisible, "locked block must show no handle")
        XCTAssertFalse(drag.beginDrag(blockID: "locked-1", atWindowPoint: CGPoint(x: 40, y: 40)))

        // Moving caret to editable block reveals handle; turning off editing hides it.
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        harness.session.textView.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)
        harness.session.textView.isEditable = false
        XCTAssertFalse(drag.isHandleVisible)
    }

    func testHoverMovesHandleOnIPadAndClearsBackToCaretBlock() async throws {
        let harness = try await makeHarness([
            paragraph("p1", "First"),
            paragraph("p2", "Second"),
        ])
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView)
        let drag = try XCTUnwrap(harness.session.textView.blockDragController)

        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        harness.session.textView.layoutIfNeeded()
        XCTAssertEqual(drag.handleBlockID, "p1")

        let p2Window = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p2")
        let p2Local = harness.session.textView.convert(p2Window, from: nil)
        drag.handleHover(at: p2Local)
        XCTAssertEqual(drag.handleBlockID, "p2")
        XCTAssertTrue(drag.isHandleVisible)

        drag.clearHover()
        XCTAssertEqual(drag.handleBlockID, "p1")
    }

    func testFoldedToggleMovesIntactWithItsChildren() async throws {
        let harness = try await makeHarness([
            toggle("t1", "Section", children: [paragraph("c1", "Hidden child")]),
            paragraph("p1", "Below"),
        ])
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView)
        let drag = try XCTUnwrap(harness.session.textView.blockDragController)
        XCTAssertFalse(harness.session.surface.isExpanded("t1"))

        let t1Pt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "t1")
        let p1Pt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p1")

        XCTAssertTrue(drag.beginDrag(blockID: "t1", atWindowPoint: t1Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: t1Pt.x, y: p1Pt.y + 24))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p1"), depth: 0))
        XCTAssertTrue(drag.endDrag())
        await harness.settle()

        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["p1", "t1", "c1"])
        XCTAssertEqual(harness.session.surface.blocks.map(\.depth), [0, 0, 1])
    }

    func testTableStaysTopLevelAndColumnInnerSurfaceReordersWithinColumn() async throws {
        // 1) Table card stays at depth 0 even when dragged sideways.
        let tableHarness = try await makeHarness(state: try tableDoc())
        addTeardownBlock { await tableHarness.close() }
        _ = try mount(tableHarness.session.textView)
        let tableDrag = try XCTUnwrap(tableHarness.session.textView.blockDragController)
        let tblPt = try blockCenterWindowPoint(
            in: tableHarness.session.textView, surface: tableHarness.session.surface, blockID: "tbl")
        let p2Pt = try blockCenterWindowPoint(
            in: tableHarness.session.textView, surface: tableHarness.session.surface, blockID: "p2")
        XCTAssertTrue(tableDrag.beginDrag(blockID: "tbl", atWindowPoint: tblPt))
        tableDrag.updateDrag(atWindowPoint: CGPoint(x: tblPt.x + 80, y: p2Pt.y + 20))
        XCTAssertEqual(
            tableDrag.currentCandidate?.dropTarget,
            NativeBlockDropTarget(destination: .after("p2"), depth: 0))
        XCTAssertTrue(tableDrag.endDrag())
        await tableHarness.settle()
        XCTAssertEqual(tableHarness.session.surface.blocks.map(\.id), ["p1", "p2", "tbl"])
        XCTAssertEqual(tableHarness.session.surface.blocks.map(\.depth), [0, 0, 0])

        // 2) Column group moves before/after in root AND inner column surface reorders within its own column.
        let colHarness = try await makeHarness(state: try columnDoc())
        addTeardownBlock { await colHarness.close() }
        _ = try mount(colHarness.session.textView)
        let colSession = try unwrapped(
            await colHarness.session.openColumn(group: "cl", column: "col-1"), "column opens")
        addTeardownBlock { await colSession.close().value }
        _ = try mount(colSession.textView)
        let innerDrag = try XCTUnwrap(colSession.textView.blockDragController)
        let aPt = try blockCenterWindowPoint(in: colSession.textView, surface: colSession.surface, blockID: "c1-a")
        let cPt = try blockCenterWindowPoint(in: colSession.textView, surface: colSession.surface, blockID: "c1-c")
        XCTAssertTrue(innerDrag.beginDrag(blockID: "c1-a", atWindowPoint: aPt))
        innerDrag.updateDrag(atWindowPoint: CGPoint(x: aPt.x, y: cPt.y + 20))
        XCTAssertTrue(innerDrag.endDrag())
        let settled = await colSession.settle()
        XCTAssertTrue(settled)
        XCTAssertEqual(colSession.surface.blocks.map(\.id), ["c1-b", "c1-c", "c1-a"])
    }

    // MARK: - Round 1 Review Regression Coverage

    /// Finding #1 & #10: a peer edit mid-drag re-resolves the target and drop line
    /// when the dragged block survives, and cancels when the dragged block is removed.
    func testPeerSurfaceChangeMidDragReResolvesTargetAndCancelsWhenDraggedBlockRemoved() async throws {
        let initialBlocks = [
            paragraph("p1", "First"),
            paragraph("p2", "Second"),
            paragraph("p3", "Third"),
            paragraph("p4", "Fourth"),
        ]
        let state = BlockNoteYjs.encode(initialBlocks, clientID: 1)
        let harness = try await makeHarness(state: state)
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView)
        let drag = try XCTUnwrap(harness.session.textView.blockDragController)

        let p1Pt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p1")
        let p3Pt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p3")

        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Pt.x, y: p3Pt.y - 4))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p2"), depth: 0))

        // Peer deletes `p2` while the user's finger holds steady mid-drag.
        let peer = YDoc(clientID: 2, gc: true)
        defer { peer.destroy() }
        try peer.applyUpdate(YUpdateDecoder.decode(state))
        let writer = BlockNoteWriter(doc: peer, schemas: BlockNoteWriter.nativePropSchemas)
        let removeP2 = try writer.deleteBlock(try writer.find("p2").item, id: "p2")
        try await harness.session.integrateServerState(removeP2)
        await harness.settle()

        XCTAssertTrue(drag.isDragging, "drag survives when another block changes")
        XCTAssertNotEqual(
            drag.currentCandidate?.dropTarget.destination, .after("p2"),
            "candidate must re-resolve instead of pointing to deleted p2")
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p3"), depth: 0))

        // Peer deletes the dragged block `p1` itself -> drag cancels cleanly.
        let removeP1 = try writer.deleteBlock(try writer.find("p1").item, id: "p1")
        try await harness.session.integrateServerState(removeP1)
        await harness.settle()
        XCTAssertFalse(drag.isDragging)
        XCTAssertFalse(drag.isDropLineVisible)
    }

    /// Finding #2: scrolling the caret block off-screen hides the handle view
    /// without clearing `handleBlockID`, so scrolling back restores it without a
    /// new selection change.
    func testHandleSurvivesScrollingOffScreenAndBackWithoutSelectionChange() async throws {
        let blocks = (0..<60).map { paragraph("p\($0)", "Paragraph number \($0) with enough text.") }
        let harness = try await makeHarness(blocks)
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView, size: CGSize(width: 390, height: 320))
        let view = harness.session.textView
        let drag = try XCTUnwrap(view.blockDragController)

        setSelection(harness, NSRange(location: try location(harness.session, "p0", 0), length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)
        XCTAssertEqual(drag.handleBlockID, "p0")

        // Scroll far below so p0 leaves the TextKit 2 viewport.
        let maxY = max(0, view.contentSize.height - view.bounds.height)
        XCTAssertGreaterThan(maxY, 300)
        view.contentOffset.y = maxY
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertEqual(drag.handleBlockID, "p0", "handleBlockID stays retained when fragment leaves viewport")

        // Scroll back to top without touching selection -> handle reappears.
        view.contentOffset.y = 0
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertEqual(drag.handleBlockID, "p0")
        XCTAssertTrue(drag.isHandleVisible, "handle must reappear on layout when caret block scrolls back in")
    }

    /// Finding #3: drop haptic and VoiceOver announcement wait for `applyStructural`'s
    /// `onSettled(true)` and do NOT fire when the engine refuses the move.
    func testDropHapticAndAnnouncementWaitForSettleAndSkipOnEngineRefusal() async throws {
        let initialBlocks = [
            paragraph("p1", "First"),
            paragraph("p2", "Second"),
            paragraph("p3", "Third"),
        ]
        let state = BlockNoteYjs.encode(initialBlocks, clientID: 1)
        let harness = try await makeHarness(state: state)
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView)
        let drag = try XCTUnwrap(harness.session.textView.blockDragController)
        let spy = SpyDragHaptics()
        drag.haptics = spy
        var announcements: [String] = []
        drag.postAnnouncement = { announcements.append($0) }

        let p1Pt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p1")
        let p3Pt = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p3")

        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Pt.x, y: p3Pt.y - 4))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p2"), depth: 0))

        // Before the replica settles, neither drop haptic nor announcement has fired.
        XCTAssertTrue(drag.endDrag())
        XCTAssertEqual(spy.drops, 0, "drop haptic must wait for onSettled(true)")
        XCTAssertTrue(announcements.isEmpty, "VoiceOver announcement must wait for onSettled(true)")
        await harness.settle()
        XCTAssertEqual(spy.drops, 1)
        XCTAssertEqual(announcements, ["Moved after Second"])

        // Now force an engine-side refusal: lock `p1` directly on the replica so the
        // surface still thinks `p1` is draggable, then drop -> engine refuses -> no haptic/announcement.
        spy.drops = 0
        announcements = []
        let p1Now = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p1")
        let p2Now = try blockCenterWindowPoint(
            in: harness.session.textView, surface: harness.session.surface, blockID: "p2")
        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Now))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Now.x, y: p2Now.y - 10))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .before("p2"), depth: 0))

        // Delete `p2` on the replica while surface hasn't yet received a patch, or
        // lock `p1` via replica doc mutation inside a no-patch inspect: lock `p1`
        // by setting an unknown prop via `DocumentEngine`? Even simpler: submit an
        // invalid move via a peer update queued right ahead of our move on a paused mailbox!
        // Here we lock `p1` directly on the replica so `DocumentEngine.prepareBlockCommand` refuses it.
        _ = await harness.session.replicaDoc { doc in
            if let element = try? BlockNoteWriter(doc: doc, schemas: BlockNoteWriter.nativePropSchemas).find("p1")
                .element
            {
                try? doc.transact(origin: .remote) { tx in
                    try YWrite.mapSet(tx, on: element, key: "unknownLockProp", .any([.string("locked")]))
                }
            }
        }
        // Surface hasn't seen `.unknownLockProp` yet (it's still in-flight or refused by engine).
        _ = drag.endDrag()
        await harness.settle()
        XCTAssertEqual(spy.drops, 0, "refused move must not fire drop haptic")
        XCTAssertTrue(announcements.isEmpty, "refused move must not post VoiceOver announcement")
    }

    /// Finding #4: `showSourceDim` unions only laid-out viewport fragments in the
    /// dragged subtree, never `.zero` frames that stretch the dim up to y=0.
    func testSourceDimUsesOnlyLaidOutSubtreeFragmentsWithoutStretchingToTop() async throws {
        var blocks: [BlockNoteBlock] = (0..<25).map { paragraph("top-\($0)", "Top paragraph \($0)") }
        var parent = paragraph("parent", "Parent with many children")
        parent.children = (0..<40).map { paragraph("child-\($0)", "Nested child paragraph \($0)") }
        blocks.append(parent)
        blocks.append(paragraph("tail", "Tail"))

        let harness = try await makeHarness(blocks)
        addTeardownBlock { await harness.close() }
        _ = try mount(harness.session.textView, size: CGSize(width: 390, height: 240))
        let view = harness.session.textView
        let drag = try XCTUnwrap(view.blockDragController)

        // Scroll so `parent` sits mid-viewport with many blocks above it and many children below.
        let parentPos = try XCTUnwrap(harness.session.surface.rangeIndex.position(for: "parent"))
        let layout = try XCTUnwrap(view.textLayoutManager)
        let content = try XCTUnwrap(layout.textContentManager)
        let parentLoc = try XCTUnwrap(
            content.location(
                content.documentRange.location,
                offsetBy: harness.session.surface.rangeIndex.entries[parentPos].range.location))
        let relocatedY = layout.textViewportLayoutController.relocateViewport(to: parentLoc)
        view.contentOffset.y = max(0, relocatedY - 80)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        layout.textViewportLayoutController.layoutViewport()

        let parentRect = try XCTUnwrap(
            NativeDropLayoutHelper.fragmentFrame(
                forBlockAt: parentPos, entries: harness.session.surface.rangeIndex.entries, contentManager: content,
                layoutManager: layout, docStart: content.documentRange.location))
        let expectedMinY = view.textContainerInset.top + parentRect.minY
        XCTAssertGreaterThan(expectedMinY, 200, "parent should sit far below document y=0")

        let parentPt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "parent")
        XCTAssertTrue(drag.beginDrag(blockID: "parent", atWindowPoint: parentPt))
        let dimFrame = try XCTUnwrap(drag.sourceDimFrame)
        XCTAssertEqual(
            dimFrame.minY, expectedMinY, accuracy: 2.0,
            "dim must start at parent's laid-out minY, not stretch to y=0 from un-laid-out children")
        drag.cancelDrag()
    }

    /// Finding #5: `handleView` stays in `orderAuxiliarySubviews`'s reading order
    /// (before the footer) and does not thrash subviews across repeated layout passes.
    func testHandleStaysInReadingOrderBeforeFooterAcrossLayoutPasses() async throws {
        let harness = try await makeHarness([paragraph("p1", "First"), paragraph("p2", "Second")])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        let footer = UIView(frame: CGRect(x: 0, y: 400, width: 390, height: 60))
        view.addSubview(footer)
        view.footerAccessoryView = footer
        _ = try mount(view)

        let drag = try XCTUnwrap(view.blockDragController)
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.setNeedsLayout()
        view.layoutIfNeeded()

        XCTAssertTrue(drag.isHandleVisible)
        let handleIdx = try XCTUnwrap(view.subviews.firstIndex { $0 === drag.handleView })
        let footerIdx = try XCTUnwrap(view.subviews.firstIndex { $0 === footer })
        XCTAssertLessThan(handleIdx, footerIdx, "drag handle must sit before footer in VoiceOver reading order")
        XCTAssertGreaterThan(drag.handleView.layer.zPosition, 0, "zPosition keeps handle visually above text")

        let orderBefore = view.subviews.map(ObjectIdentifier.init)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertEqual(view.subviews.map(ObjectIdentifier.init), orderBefore, "subview order must stay stable")
    }

    /// Finding #6: a bounds size change cancels an active drag; a content shift
    /// at unchanged size re-resolves the drop target and drop line.
    func testLayoutSizeChangeCancelsDragAndContentShiftReResolvesTarget() async throws {
        let blocks = (0..<20).map { paragraph("p\($0)", "Paragraph \($0)") }
        let harness = try await makeHarness(blocks)
        addTeardownBlock { await harness.close() }
        let window = try mount(harness.session.textView, size: CGSize(width: 390, height: 400))
        let view = harness.session.textView
        let drag = try XCTUnwrap(view.blockDragController)

        // 1) Content shift (scroll / geometry shift without bounds size change) re-resolves target.
        let p0Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p0")
        let p2Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p2")
        XCTAssertTrue(drag.beginDrag(blockID: "p0", atWindowPoint: p0Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p0Pt.x, y: p2Pt.y - 4))
        let beforeTarget = drag.currentCandidate?.dropTarget
        XCTAssertEqual(beforeTarget, NativeBlockDropTarget(destination: .after("p1"), depth: 0))

        view.contentOffset.y = 140
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isDragging, "content shift at unchanged size keeps drag active")
        XCTAssertNotEqual(
            drag.currentCandidate?.dropTarget, beforeTarget,
            "content shift must re-resolve target against new geometry")

        // 2) Bounds size change (rotation / Split View) cancels the drag.
        view.frame = CGRect(x: 0, y: 0, width: 320, height: window.bounds.height)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertFalse(drag.isDragging, "bounds size change must cancel active drag")
        XCTAssertFalse(drag.isDropLineVisible)
    }

    /// Finding #7 & #10: auto-scroll advances `contentOffset.y`, re-resolves the drop
    /// target on a long document, and inside a stacked `ColumnTextContainer` lays out
    /// before resolving and clamps strictly to the active column's region.
    func testAutoScrollAdvancesOffsetReResolvesTargetAndClampsInsideColumnContainer() async throws {
        // Part A: standalone long NativeTextView auto-scrolls and updates drop target.
        let longBlocks = (0..<40).map { paragraph("p\($0)", "Scrollable paragraph \($0)") }
        let harness = try await makeHarness(longBlocks)
        addTeardownBlock { await harness.close() }
        let window = try mount(harness.session.textView, size: CGSize(width: 390, height: 320))
        let view = harness.session.textView
        let drag = try XCTUnwrap(view.blockDragController)

        let p0Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p0")
        XCTAssertTrue(drag.beginDrag(blockID: "p0", atWindowPoint: p0Pt))
        // Move finger into bottom 56 pt edge zone.
        let bottomEdgePt = CGPoint(x: p0Pt.x, y: window.bounds.maxY - 8)
        drag.updateDrag(atWindowPoint: bottomEdgePt)
        let targetBeforeScroll = drag.currentCandidate?.dropTarget
        let offsetBefore = view.contentOffset.y

        for _ in 0..<8 {
            XCTAssertTrue(drag.performAutoScrollStep(dt: 1.0 / 30.0))
        }
        XCTAssertGreaterThan(view.contentOffset.y, offsetBefore + 40, "auto-scroll must advance offset")
        XCTAssertNotEqual(
            drag.currentCandidate?.dropTarget, targetBeforeScroll,
            "auto-scroll must re-resolve drop target each frame")
        drag.cancelDrag()

        // Part B: stacked ColumnTextContainer lays out active column and clamps to col-1's region.
        let doc = YDoc(clientID: 1, gc: true)
        defer { doc.destroy() }
        let base = BlockNoteYjs.encode([paragraph("root", "Root")], clientID: 1)
        try doc.applyUpdate(YUpdateDecoder.decode(base))
        let root = try XCTUnwrap(doc.share[BlockNoteYjs.fragmentField])
        guard case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content else {
            return XCTFail("missing root group")
        }
        try doc.transact { tx in
            let cl = YType(typeRef: .xmlElement(nodeName: "columnList"))
            _ = try YWrite.insertAfter(tx, into: group, after: nil, [.type(cl)])
            try YWrite.mapSet(tx, on: cl, key: "id", .any([.string("cl")]))
            var lastCol: YItem?
            for colID in ["col-1", "col-2"] {
                let col = YType(typeRef: .xmlElement(nodeName: "column"))
                lastCol = try YWrite.insertAfter(tx, into: cl, after: lastCol, [.type(col)])
                try YWrite.mapSet(tx, on: col, key: "id", .any([.string(colID)]))
                try YWrite.mapSet(tx, on: col, key: "width", .any([.int(1)]))
                var lastBlock: YItem?
                for idx in 0..<25 {
                    let c = YType(typeRef: .xmlElement(nodeName: "blockContainer"))
                    lastBlock = try YWrite.insertAfter(tx, into: col, after: lastBlock, [.type(c)])
                    try YWrite.mapSet(tx, on: c, key: "id", .any([.string("\(colID)-\(idx)")]))
                    let p = YType(typeRef: .xmlElement(nodeName: "paragraph"))
                    _ = try YWrite.insertAfter(tx, into: c, after: nil, [.type(p)])
                    for (k, v) in Self.paragraphProps { try YWrite.mapSet(tx, on: p, key: k, .any([v])) }
                    let t = YType(typeRef: .xmlText)
                    _ = try YWrite.insertAfter(tx, into: p, after: nil, [.type(t)])
                    try t.insert(0, "\(colID) line \(idx)", nil)
                }
            }
        }
        let colState = try YStateEncoder.encodeStateAsUpdate(doc)
        let colHarness = try await makeHarness(state: colState)
        addTeardownBlock { await colHarness.close() }
        let col1 = try unwrapped(await colHarness.session.openColumn(group: "cl", column: "col-1"))
        let col2 = try unwrapped(await colHarness.session.openColumn(group: "cl", column: "col-2"))
        addTeardownBlock {
            await col1.close().value
            await col2.close().value
        }

        let colWindow = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 320))
        let container = ColumnTextContainer(frame: colWindow.bounds)
        colWindow.addSubview(container)
        colWindow.isHidden = false
        windows.append(colWindow)
        container.show([col1.textView, col2.textView], widths: [1, 1], active: 0)
        container.layoutIfNeeded()
        // Trigger a second pass once TextKit measures content heights.
        col1.textView.textLayoutManager?.textViewportLayoutController.layoutViewport()
        col2.textView.textLayoutManager?.textViewportLayoutController.layoutViewport()
        container.setNeedsLayout()
        container.layoutIfNeeded()

        let col1Bounds = try XCTUnwrap(container.scrollBounds(for: col1.textView))
        XCTAssertLessThan(
            col1Bounds.upperBound, container.contentSize.height - container.bounds.height - 50,
            "col-1 bounds must stop well before col-2's bottom")

        let colDrag = try XCTUnwrap(col1.textView.blockDragController)
        let startColPt = try blockCenterWindowPoint(in: col1.textView, surface: col1.surface, blockID: "col-1-0")
        XCTAssertTrue(colDrag.beginDrag(blockID: "col-1-0", atWindowPoint: startColPt))
        colDrag.updateDrag(atWindowPoint: CGPoint(x: startColPt.x, y: colWindow.bounds.maxY - 6))
        let initialCol1Offset = col1.textView.contentOffset.y

        // Step once: container lays out col1 immediately so col1.textView.contentOffset tracks it.
        XCTAssertTrue(colDrag.performAutoScrollStep(dt: 1.0 / 30.0))
        XCTAssertGreaterThan(
            col1.textView.contentOffset.y, initialCol1Offset,
            "ColumnTextContainer must lay out col-1 immediately during auto-scroll")

        // Step many times: must advance the container and clamp at col-1's settled region, never spilling into col-2.
        for _ in 0..<80 {
            _ = colDrag.performAutoScrollStep(dt: 1.0 / 20.0)
        }
        let settledCol1Bounds = try XCTUnwrap(container.scrollBounds(for: col1.textView))
        XCTAssertLessThan(
            settledCol1Bounds.upperBound, container.contentSize.height - container.bounds.height - 50,
            "col-1 settled bounds must still stop well before col-2's bottom")
        XCTAssertGreaterThan(container.contentOffset.y, 100, "auto-scroll must advance the column container")
        XCTAssertLessThanOrEqual(
            container.contentOffset.y, settledCol1Bounds.upperBound + 0.5,
            "auto-scroll in col-1 must clamp to col-1's region, never spilling into col-2")
        colDrag.cancelDrag()
    }

    /// Finding #8: `willResignActive` cancels an active drag, hiding the handle resets
    /// pointer-hover highlight, and RTL uses `textContainerInset.right` as leading inset.
    func testResignActiveCancelsDragHoverResetsOnHideAndRTLUsesTrailingInset() async throws {
        let harness = try await makeHarness([paragraph("p1", "First"), paragraph("p2", "Second")])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)

        // 1) willResignActive cancels an active drag.
        let p1Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p1")
        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Pt))
        XCTAssertTrue(drag.isDragging)
        NotificationCenter.default.post(name: UIApplication.willResignActiveNotification, object: nil)
        XCTAssertFalse(drag.isDragging, "willResignActive must cancel an active drag")

        // 2) Pointer hover highlight resets when handle hides.
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.layoutIfNeeded()
        drag.handleView.setPointerHoveringForTesting(true)
        XCTAssertTrue(drag.handleView.isShowingHighlightChrome)
        view.isEditable = false
        XCTAssertFalse(drag.handleView.isShowingHighlightChrome, "hover highlight must clear when hidden")
        view.isEditable = true
        view.layoutIfNeeded()
        XCTAssertFalse(drag.handleView.isShowingHighlightChrome, "hover highlight must stay cleared on re-show")

        // 3) RTL uses textContainerInset.right as leading inset (not .left).
        view.semanticContentAttribute = .forceRightToLeft
        view.textContainerInset = UIEdgeInsets(top: 16, left: 10, bottom: 16, right: 32)
        view.layoutIfNeeded()
        drag.layoutHandle()
        let expectedRTLX = min(
            view.bounds.width - NativeBlockDragMetrics.handleWidth,
            view.bounds.width - view.textContainerInset.right)
        XCTAssertEqual(drag.handleView.frame.minX, round(expectedRTLX), accuracy: 1.0)

        let line = NativeDropLayoutHelper.makeDropLineView()
        NativeDropLayoutHelper.layoutDropLine(line, indicatorY: 40, depth: 0, in: view)
        XCTAssertEqual(line.frame.maxX, view.bounds.width - 32, accuracy: 1.0, "RTL drop line starts at right inset")
        XCTAssertEqual(line.frame.minX, 10, accuracy: 1.0, "RTL drop line ends at left inset")
    }

    /// Finding #9: handle keeps its 20 pt visual width where the gutter leaves room for it and
    /// is clamped to the gutter otherwise (strictly clear of the text's leading edge) with a
    /// 44×44 outward hit target, preview
    /// height grows without a 76 pt cap at AX Dynamic Type, grip icon scales, and
    /// shadow uses a design-system token instead of raw `UIColor.black`.
    func testDesignSystemHandleHitTarget44x44DynamicTypePreviewHeightScaledGripAndTokenShadow() async throws {
        let harness = try await makeHarness([
            paragraph("p1", "A moderately long paragraph that wraps cleanly onto two lines at large sizes")
        ])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)

        // The gutter is `inset.left + lineFragmentPadding` wide (16 pt, the line fragment padding
        // being zero), which is less than the handle's 20 pt: the frame is clamped to it, one
        // point clear of the text. The hit target expands vertically and outward away from text to
        // 44×44 pt (`x in [-29, 15)`).
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.layoutIfNeeded()
        let textLead = view.textContainerInset.left + view.textContainer.lineFragmentPadding
        XCTAssertEqual(
            drag.handleView.bounds.size,
            CGSize(width: min(NativeBlockDragMetrics.handleWidth, textLead - 1), height: 44))
        XCTAssertLessThan(
            drag.handleView.frame.maxX, view.textContainerInset.left + view.textContainer.lineFragmentPadding)
        XCTAssertTrue(drag.handleView.point(inside: CGPoint(x: -10, y: 22), with: nil))
        XCTAssertTrue(drag.handleView.point(inside: CGPoint(x: -29, y: 22), with: nil))
        XCTAssertFalse(drag.handleView.point(inside: CGPoint(x: -30, y: 22), with: nil))
        XCTAssertFalse(drag.handleView.point(inside: CGPoint(x: 20, y: 22), with: nil))
        XCTAssertFalse(drag.handleView.point(inside: CGPoint(x: 21, y: 22), with: nil))
        XCTAssertFalse(drag.handleView.point(inside: CGPoint(x: 32, y: 22), with: nil))

        // Preview grows past 76 pt and scales its grip icon at Accessibility Extra Extra Extra Large.
        let largeControls = NativeBlockControls(textView: view)
        view.traitOverrides.preferredContentSizeCategory = .large
        view.updateTraitsIfNeeded()
        let defaultPreview = NativeBlockDragPreviewView(
            block: harness.session.surface.blocks[0], childCount: 2, controls: largeControls, maxWidth: 320)

        view.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        view.updateTraitsIfNeeded()
        let axPreview = NativeBlockDragPreviewView(
            block: harness.session.surface.blocks[0], childCount: 2, controls: largeControls, maxWidth: 320)

        XCTAssertGreaterThan(axPreview.frame.height, 76, "AX Dynamic Type preview must not clip at 76 pt")
        XCTAssertGreaterThan(axPreview.gripPointSize, defaultPreview.gripPointSize, "preview grip icon must scale")

        let expectedShadow = largeControls.color(\.surfaceScrim).withAlphaComponent(1).cgColor
        XCTAssertEqual(axPreview.layer.shadowColor, expectedShadow, "shadow must come from surfaceScrim token")
    }

    /// Finding #10: card long-press path accepts attachment cards and dividers while
    /// refusing prose blocks so text selection is never contested.
    func testCardLongPressAcceptsCardsAndDividerAndRejectsProse() async throws {
        let doc = YDoc(clientID: 1, gc: true)
        defer { doc.destroy() }
        let base = BlockNoteYjs.encode(
            [
                paragraph("p1", "Plain prose paragraph"),
                BlockNoteBlock(node: "divider", props: [], runs: [], id: "div1"),
            ], clientID: 1)
        try doc.applyUpdate(YUpdateDecoder.decode(base))
        let root = try XCTUnwrap(doc.share[BlockNoteYjs.fragmentField])
        guard case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content else {
            return XCTFail("missing root group")
        }
        try doc.transact { tx in
            let container = YType(typeRef: .xmlElement(nodeName: "blockContainer"))
            let last = YBlockProjection.children(of: group, includeFormats: false).last
            _ = try YWrite.insertAfter(tx, into: group, after: last, [.type(container)])
            try YWrite.mapSet(tx, on: container, key: "id", .any([.string("tbl1")]))
            let table = YType(typeRef: .xmlElement(nodeName: "table"))
            _ = try YWrite.insertAfter(tx, into: container, after: nil, [.type(table)])
            try YWrite.mapSet(tx, on: table, key: "textColor", .any([.string("default")]))
            let row = YType(typeRef: .xmlElement(nodeName: "tableRow"))
            _ = try YWrite.insertAfter(tx, into: table, after: nil, [.type(row)])
            let cell = YType(typeRef: .xmlElement(nodeName: "tableCell"))
            _ = try YWrite.insertAfter(tx, into: row, after: nil, [.type(cell)])
            for (k, v) in [
                ("backgroundColor", YAnyValue.string("default")), ("colspan", .int(1)), ("rowspan", .int(1)),
                ("textAlignment", .string("left")), ("textColor", .string("default")),
            ] {
                try YWrite.mapSet(tx, on: cell, key: k, .any([v]))
            }
            let para = YType(typeRef: .xmlElement(nodeName: "tableParagraph"))
            _ = try YWrite.insertAfter(tx, into: cell, after: nil, [.type(para)])
            let t = YType(typeRef: .xmlText)
            _ = try YWrite.insertAfter(tx, into: para, after: nil, [.type(t)])
            try t.insert(0, "Cell", nil)
        }
        let harness = try await makeHarness(state: try YStateEncoder.encodeStateAsUpdate(doc))
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)

        let p1Local = view.convert(
            try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p1"), from: nil)
        let divLocal = view.convert(
            try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "div1"), from: nil)
        let tblLocal = view.convert(
            try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "tbl1"), from: nil)

        XCTAssertNil(drag.cardBlockID(at: p1Local))
        XCTAssertFalse(drag.canBeginCardLongPress(at: p1Local), "prose paragraph must reject card long-press")

        XCTAssertEqual(drag.cardBlockID(at: divLocal), "div1")
        XCTAssertTrue(drag.canBeginCardLongPress(at: divLocal), "divider must accept card long-press")

        XCTAssertEqual(drag.cardBlockID(at: tblLocal), "tbl1")
        XCTAssertTrue(drag.canBeginCardLongPress(at: tblLocal), "table card must accept card long-press")

        // A pointer over the table brings the handle there; the card still drags right beside it.
        drag.handleHover(at: tblLocal)
        XCTAssertEqual(drag.handleBlockID, "tbl1")
        let beside = CGPoint(x: DocsSpacing.rowMinHeight - 1, y: drag.handleView.frame.midY)
        XCTAssertFalse(drag.handleView.frame.contains(beside))
        XCTAssertTrue(drag.canBeginCardLongPress(at: beside))
    }

    /// Finding #10: sliding left on a nested block un-nests it to depth 0 and one undo restores it.
    func testHorizontalSlideLeftUnnestsChildBlockAndUndoesInOneStep() async throws {
        var parent = bullet("b1", "Parent bullet")
        parent.children = [paragraph("c1", "Nested child")]
        let harness = try await makeHarness([parent, paragraph("p2", "Trailing")])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)

        XCTAssertEqual(harness.session.surface.blocks.map(\.depth), [0, 1, 0])
        let c1Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "c1")
        XCTAssertTrue(drag.beginDrag(blockID: "c1", atWindowPoint: c1Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: c1Pt.x - 48, y: c1Pt.y))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("b1"), depth: 0))
        XCTAssertTrue(drag.endDrag())
        await harness.settle()

        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["b1", "c1", "p2"])
        XCTAssertEqual(harness.session.surface.blocks.map(\.depth), [0, 0, 0])

        XCTAssertTrue(harness.input.undo())
        await harness.settle()
        XCTAssertEqual(harness.session.surface.blocks.map(\.depth), [0, 1, 0])
    }

    // MARK: - Round 2 Review Regression Coverage

    /// Finding #1: handle hit area may expand vertically and outward away from text,
    /// but never past the text's leading edge (`textContainerInset + lineFragmentPadding + depthIndent`,
    /// RTL-mirrored). A tap at the line start must reach the text view, not the handle.
    func testHitTestAtTextStartReachesTextViewNotHandleInDocumentColumnAndRTL() async throws {
        // 1) Document (LTR, depth 0 and depth 1).
        var parent = bullet("b1", "Parent item")
        parent.children = [paragraph("c1", "Nested child")]
        let harness = try await makeHarness([paragraph("p1", "Hello world"), parent])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)

        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)
        let p1Y = drag.handleView.frame.midY
        let p1TextLeadX = view.textContainerInset.left + view.textContainer.lineFragmentPadding

        // Tap at the exact line start and first character reaches the text view, not the handle.
        let hitAtStart = view.hitTest(CGPoint(x: p1TextLeadX, y: p1Y), with: nil)
        XCTAssertNotNil(hitAtStart)
        XCTAssertTrue(hitAtStart !== drag.handleView, "tap at line start must reach text view, not handle")
        XCTAssertFalse(
            drag.handleView.point(
                inside: view.convert(CGPoint(x: p1TextLeadX, y: p1Y), to: drag.handleView), with: nil),
            "handle hit area must not include the text's leading edge")
        let hitFirstChar = view.hitTest(CGPoint(x: p1TextLeadX + 4, y: p1Y), with: nil)
        XCTAssertTrue(hitFirstChar !== drag.handleView, "tap on first characters must reach text view, not handle")
        // Tapping the handle's margin center still hits the handle.
        XCTAssertTrue(
            view.hitTest(CGPoint(x: drag.handleView.frame.midX, y: p1Y), with: nil) === drag.handleView,
            "tap on handle margin must still hit handle")

        // Nested depth 1: outward expansion away from text works, text start still reaches text view.
        setSelection(harness, NSRange(location: try location(harness.session, "c1", 0), length: 0))
        view.layoutIfNeeded()
        let c1Y = drag.handleView.frame.midY
        let gutter = NativeDropLayoutHelper.scaledListGutter(for: view)
        let c1TextLeadX = view.textContainerInset.left + view.textContainer.lineFragmentPadding + gutter
        XCTAssertTrue(
            view.hitTest(CGPoint(x: c1TextLeadX, y: c1Y), with: nil) !== drag.handleView,
            "tap at nested line start must reach text view")
        let outwardPt = CGPoint(x: max(1, drag.handleView.frame.minX - 6), y: c1Y)
        XCTAssertTrue(
            view.hitTest(outwardPt, with: nil) === drag.handleView,
            "handle hit area must expand outward away from text into leading margin")

        // 2) Column (LTR, narrow 4 pt inset -> text starts at 9 pt).
        let colHarness = try await makeHarness(state: try columnDoc())
        addTeardownBlock { await colHarness.close() }
        let colSession = try unwrapped(await colHarness.session.openColumn(group: "cl", column: "col-1"))
        addTeardownBlock { await colSession.close().value }
        let colView = colSession.textView
        colView.textContainerInset = UIEdgeInsets(top: 6, left: 4, bottom: 6, right: 4)
        _ = try mount(colView)
        let colDrag = try XCTUnwrap(colView.blockDragController)
        colSession.input?.focus(at: "c1-a", offset: 0)
        colView.layoutIfNeeded()
        XCTAssertTrue(colDrag.isHandleVisible)
        let colY = colDrag.handleView.frame.midY
        let colTextLeadX = colView.textContainerInset.left + colView.textContainer.lineFragmentPadding
        XCTAssertTrue(
            colView.hitTest(CGPoint(x: colTextLeadX, y: colY), with: nil) !== colDrag.handleView,
            "tap at column line start must reach text view, not handle")
        XCTAssertTrue(
            colView.hitTest(CGPoint(x: colTextLeadX + 6, y: colY), with: nil) !== colDrag.handleView,
            "tap on first characters in column must reach text view, not handle")
        XCTAssertTrue(
            colView.hitTest(CGPoint(x: colTextLeadX - 4, y: colY), with: nil) === colDrag.handleView,
            "tap in column margin left of text start must still hit handle")

        // 3) RTL mirrored: text starts at bounds.width - inset.right - lineFragmentPadding.
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.semanticContentAttribute = .forceRightToLeft
        view.textContainerInset = UIEdgeInsets(top: 16, left: 10, bottom: 16, right: 16)
        view.layoutIfNeeded()
        drag.layoutHandle()
        let rtlY = drag.handleView.frame.midY
        let rtlTextLeadX = view.bounds.width - view.textContainerInset.right - view.textContainer.lineFragmentPadding
        XCTAssertTrue(
            view.hitTest(CGPoint(x: rtlTextLeadX, y: rtlY), with: nil) !== drag.handleView,
            "RTL tap at line start must reach text view, not handle")
        XCTAssertTrue(
            view.hitTest(CGPoint(x: rtlTextLeadX - 6, y: rtlY), with: nil) !== drag.handleView,
            "RTL tap on first characters must reach text view, not handle")
        XCTAssertTrue(
            view.hitTest(CGPoint(x: rtlTextLeadX + 6, y: rtlY), with: nil) === drag.handleView,
            "RTL tap in trailing margin away from text must hit handle")
    }

    /// Finding #2: in `orderAuxiliarySubviews`, the drag handle sits after its own
    /// row's block controls (checkbox/toggle) so it wins hit-testing over its own
    /// pixels while keeping sensible row-by-row reading order.
    func testHandleReordersAfterItsNewRowsControlsWithoutALayoutPass() async throws {
        let harness = try await makeHarness([
            check("c1", "First checklist item"),
            toggle("t1", "Toggle row", children: [paragraph("t1-c", "Child")]),
        ])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)
        setSelection(harness, NSRange(location: try location(harness.session, "c1", 0), length: 0))
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let toggle1 = try XCTUnwrap(view.blockControls.toggleButtons["t1"])

        // A caret move within the laid-out viewport moves the handle without a layout pass.
        setSelection(harness, NSRange(location: try location(harness.session, "t1", 0), length: 0))
        let handleIdx = try XCTUnwrap(view.subviews.firstIndex { $0 === drag.handleView })
        let toggle1Idx = try XCTUnwrap(view.subviews.firstIndex { $0 === toggle1 })
        XCTAssertGreaterThan(handleIdx, toggle1Idx, "the handle must order after its new row's toggle at once")
    }

    func testCheckboxAndToggleRowHandleWinsHitTestOverItsOwnPixels() async throws {
        let harness = try await makeHarness([
            check("c1", "First checklist item"),
            toggle("t1", "Toggle row", children: [paragraph("t1-c", "Child")]),
            check("c2", "Second checklist item"),
        ])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)

        // Caret on first checklist row c1.
        setSelection(harness, NSRange(location: try location(harness.session, "c1", 0), length: 0))
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)
        let checkbox1 = try XCTUnwrap(view.blockControls.checkboxes["c1"])
        let toggle1 = try XCTUnwrap(view.blockControls.toggleButtons["t1"])

        let checkbox1Idx = try XCTUnwrap(view.subviews.firstIndex { $0 === checkbox1 })
        let handleIdx = try XCTUnwrap(view.subviews.firstIndex { $0 === drag.handleView })
        let toggle1Idx = try XCTUnwrap(view.subviews.firstIndex { $0 === toggle1 })
        XCTAssertGreaterThan(handleIdx, checkbox1Idx, "handle must order after its own row's checkbox for hit-testing")
        XCTAssertLessThan(handleIdx, toggle1Idx, "handle must stay before the next row's controls in reading order")

        // Handle pixels overlapping checkbox.frame (x=11..<55), including right edge of grip, must hit handle.
        let handleCenter = CGPoint(x: drag.handleView.frame.midX, y: drag.handleView.frame.midY)
        let handleOverlap = CGPoint(x: drag.handleView.frame.maxX - 4, y: drag.handleView.frame.midY)
        XCTAssertTrue(checkbox1.frame.contains(handleOverlap), "sanity check: checkbox frame overlaps handle pixels")
        XCTAssertTrue(
            view.hitTest(handleCenter, with: nil) === drag.handleView,
            "handle must win hit-test at its center on a checkbox row")
        XCTAssertTrue(
            view.hitTest(handleOverlap, with: nil) === drag.handleView,
            "handle must win hit-test over its own pixels overlapping the checkbox's 44 pt frame")
        // Checkbox center (x=33) sits past the text leading edge, so checkbox must still win.
        let checkboxCenter = CGPoint(x: checkbox1.frame.midX, y: checkbox1.frame.midY)
        XCTAssertTrue(
            view.hitTest(checkboxCenter, with: nil) === checkbox1,
            "checkbox must still win taps on its own icon")

        // Move caret to toggle row t1 -> handle orders after toggle1 and before checkbox2.
        setSelection(harness, NSRange(location: try location(harness.session, "t1", 0), length: 0))
        view.setNeedsLayout()
        view.layoutIfNeeded()
        let checkbox2 = try XCTUnwrap(view.blockControls.checkboxes["c2"])
        let t1Idx = try XCTUnwrap(view.subviews.firstIndex { $0 === toggle1 })
        let t1HandleIdx = try XCTUnwrap(view.subviews.firstIndex { $0 === drag.handleView })
        let c2Idx = try XCTUnwrap(view.subviews.firstIndex { $0 === checkbox2 })
        XCTAssertGreaterThan(t1HandleIdx, t1Idx, "handle must order after its own row's toggle button")
        XCTAssertLessThan(t1HandleIdx, c2Idx, "handle must stay before following rows' controls")
        let toggleOverlap = CGPoint(x: drag.handleView.frame.maxX - 4, y: drag.handleView.frame.midY)
        XCTAssertTrue(toggle1.frame.contains(toggleOverlap), "sanity check: toggle frame overlaps handle pixels")
        XCTAssertTrue(
            view.hitTest(toggleOverlap, with: nil) === drag.handleView,
            "handle must win hit-test over its own pixels on a toggle row")
        XCTAssertTrue(
            view.hitTest(CGPoint(x: toggle1.frame.midX, y: toggle1.frame.midY), with: nil) === toggle1,
            "toggle button must still win taps on its own disclosure icon")
    }

    /// Finding #3: removing the text view from its window tears down the handle,
    /// and returning it to a window restores the handle without a selection change.
    func testHandleReturnsAfterACancelledComposition() async throws {
        let harness = try await makeHarness([paragraph("p1", "First"), paragraph("p2", "Second")])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 5), length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)

        view.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0))
        XCTAssertFalse(drag.isHandleVisible, "composition hides the handle")
        // Deleting the marked text cancels the composition without a selection change.
        view.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
        await harness.settle()
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible, "the handle returns once the composition ends")
        XCTAssertEqual(drag.handleBlockID, "p1")
    }

    func testHandleReappearsAfterWindowRemovalAndReturnWithoutSelectionChange() async throws {
        let harness = try await makeHarness([
            paragraph("p1", "First"),
            paragraph("p2", "Second"),
        ])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        let window = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)

        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)
        XCTAssertEqual(drag.handleBlockID, "p1")

        // Simulate navigation push or full-screen cover removing the text view from the window.
        view.removeFromSuperview()
        XCTAssertFalse(drag.isHandleVisible)
        XCTAssertNil(drag.handleBlockID)

        // Return to the window without touching selection -> handle must reappear.
        window.addSubview(view)
        view.frame = window.bounds
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertEqual(drag.handleBlockID, "p1", "returning to a window must restore handleBlockID")
        XCTAssertTrue(drag.isHandleVisible, "handle must reappear after returning to a window")
    }

    /// Finding #4: a keyboard-like or banner-like height change keeps an active drag
    /// alive and re-resolves the drop target; width or horizontal size-class changes cancel.
    func testKeyboardHeightChangeKeepsDragAliveAndReResolvesWhileWidthAndSizeClassCancel() async throws {
        let blocks = (0..<20).map { paragraph("p\($0)", "Paragraph \($0)") }
        let harness = try await makeHarness(blocks)
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view, size: CGSize(width: 390, height: 500))
        let drag = try XCTUnwrap(view.blockDragController)

        let p0Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p0")
        let p4Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p4")
        XCTAssertTrue(drag.beginDrag(blockID: "p0", atWindowPoint: p0Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p0Pt.x, y: p4Pt.y - 4))
        let targetBefore = drag.currentCandidate?.dropTarget
        XCTAssertEqual(targetBefore, NativeBlockDropTarget(destination: .after("p3"), depth: 0))

        // Keyboard/banner animation: height shrinks and top shifts down while width stays 390.
        view.frame = CGRect(x: 0, y: 72, width: 390, height: 260)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isDragging, "bounds height change must keep active drag alive")
        XCTAssertTrue(drag.isDropLineVisible, "drop line must remain visible after height change")
        XCTAssertNotEqual(
            drag.currentCandidate?.dropTarget, targetBefore,
            "height/origin change must re-resolve the drop target against the new geometry")

        // Width change still cancels.
        view.frame = CGRect(x: 0, y: 72, width: 320, height: 260)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        XCTAssertFalse(drag.isDragging, "bounds width change must cancel active drag")

        // Horizontal size-class change still cancels.
        view.traitOverrides.horizontalSizeClass = .compact
        view.updateTraitsIfNeeded()
        view.layoutIfNeeded()
        let p0Again = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p0")
        XCTAssertTrue(drag.beginDrag(blockID: "p0", atWindowPoint: p0Again))
        XCTAssertTrue(drag.isDragging)
        view.traitOverrides.horizontalSizeClass = .regular
        view.updateTraitsIfNeeded()
        view.layoutIfNeeded()
        XCTAssertFalse(drag.isDragging, "horizontal size-class change must cancel active drag")
    }

    /// Finding #5: auto-scroll clamps only in the direction of travel and never
    /// snaps opposite to velocity when starting outside a column's scroll bounds.
    func testAutoScrollNeverMovesOppositeToVelocityOutsideColumnBounds() async throws {
        // Pure directional-clamp invariants.
        // Moving up while already above minOffset -> no movement (never snaps down).
        XCTAssertEqual(
            NativeBlockDragAutoScroll.clampedNextOffset(
                currentOffset: 450, velocity: -600, dt: 1.0 / 30.0, minOffset: 602, maxOffset: 900),
            450)
        // Moving up within bounds -> advances up and clamps at minOffset.
        XCTAssertEqual(
            NativeBlockDragAutoScroll.clampedNextOffset(
                currentOffset: 610, velocity: -600, dt: 1.0 / 30.0, minOffset: 602, maxOffset: 900),
            602)
        // Moving down while already past maxOffset -> no movement (never snaps up).
        XCTAssertEqual(
            NativeBlockDragAutoScroll.clampedNextOffset(
                currentOffset: 450, velocity: 600, dt: 1.0 / 30.0, minOffset: 0, maxOffset: 280),
            450)
        // Moving down from above minOffset -> advances smoothly by v*dt (never snaps straight to minOffset).
        XCTAssertEqual(
            NativeBlockDragAutoScroll.clampedNextOffset(
                currentOffset: 450, velocity: 600, dt: 1.0 / 30.0, minOffset: 602, maxOffset: 900),
            470)

        let doc = YDoc(clientID: 1, gc: true)
        defer { doc.destroy() }
        let base = BlockNoteYjs.encode([paragraph("root", "Root")], clientID: 1)
        try doc.applyUpdate(YUpdateDecoder.decode(base))
        let root = try XCTUnwrap(doc.share[BlockNoteYjs.fragmentField])
        guard case .type(let group)? = YBlockProjection.children(of: root, includeFormats: false).first?.content else {
            return XCTFail("missing root group")
        }
        try doc.transact { tx in
            let cl = YType(typeRef: .xmlElement(nodeName: "columnList"))
            _ = try YWrite.insertAfter(tx, into: group, after: nil, [.type(cl)])
            try YWrite.mapSet(tx, on: cl, key: "id", .any([.string("cl")]))
            var lastCol: YItem?
            for colID in ["col-1", "col-2"] {
                let col = YType(typeRef: .xmlElement(nodeName: "column"))
                lastCol = try YWrite.insertAfter(tx, into: cl, after: lastCol, [.type(col)])
                try YWrite.mapSet(tx, on: col, key: "id", .any([.string(colID)]))
                try YWrite.mapSet(tx, on: col, key: "width", .any([.int(1)]))
                var lastBlock: YItem?
                for idx in 0..<25 {
                    let c = YType(typeRef: .xmlElement(nodeName: "blockContainer"))
                    lastBlock = try YWrite.insertAfter(tx, into: col, after: lastBlock, [.type(c)])
                    try YWrite.mapSet(tx, on: c, key: "id", .any([.string("\(colID)-\(idx)")]))
                    let p = YType(typeRef: .xmlElement(nodeName: "paragraph"))
                    _ = try YWrite.insertAfter(tx, into: c, after: nil, [.type(p)])
                    for (k, v) in Self.paragraphProps { try YWrite.mapSet(tx, on: p, key: k, .any([v])) }
                    let t = YType(typeRef: .xmlText)
                    _ = try YWrite.insertAfter(tx, into: p, after: nil, [.type(t)])
                    try t.insert(0, "\(colID) line \(idx)", nil)
                }
            }
        }
        let colHarness = try await makeHarness(state: try YStateEncoder.encodeStateAsUpdate(doc))
        addTeardownBlock { await colHarness.close() }
        let col1 = try unwrapped(await colHarness.session.openColumn(group: "cl", column: "col-1"))
        let col2 = try unwrapped(await colHarness.session.openColumn(group: "cl", column: "col-2"))
        addTeardownBlock {
            await col1.close().value
            await col2.close().value
        }

        let colWindow = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 320))
        let container = ColumnTextContainer(frame: colWindow.bounds)
        colWindow.addSubview(container)
        colWindow.isHidden = false
        windows.append(colWindow)
        container.show([col1.textView, col2.textView], widths: [1, 1], active: 0)
        container.layoutIfNeeded()
        col1.textView.textLayoutManager?.textViewportLayoutController.layoutViewport()
        col2.textView.textLayoutManager?.textViewportLayoutController.layoutViewport()
        container.setNeedsLayout()
        container.layoutIfNeeded()

        let col1Bounds = try XCTUnwrap(container.scrollBounds(for: col1.textView))
        let col2Bounds = try XCTUnwrap(container.scrollBounds(for: col2.textView))
        XCTAssertLessThan(col1Bounds.upperBound + 40, col2Bounds.lowerBound, "columns must have a straddle band")

        // Straddle the boundary: container is above col-2's lowerBound and below col-1's upperBound.
        let straddleOffset = round((col1Bounds.upperBound + col2Bounds.lowerBound) / 2)
        container.contentOffset.y = straddleOffset
        container.setNeedsLayout()
        container.layoutIfNeeded()

        // 1) Dragging in col-2 with upward velocity (already above col-2's minBound) must NOT snap downward.
        let col2Drag = try XCTUnwrap(col2.textView.blockDragController)
        let col2Start = try blockCenterWindowPoint(in: col2.textView, surface: col2.surface, blockID: "col-2-0")
        XCTAssertTrue(col2Drag.beginDrag(blockID: "col-2-0", atWindowPoint: col2Start))
        col2Drag.updateDrag(atWindowPoint: CGPoint(x: col2Start.x, y: colWindow.bounds.minY + 4))
        XCTAssertFalse(
            col2Drag.performAutoScrollStep(dt: 1.0 / 30.0),
            "upward auto-scroll must not move when already above column minBound")
        XCTAssertEqual(
            container.contentOffset.y, straddleOffset, accuracy: 0.01,
            "upward auto-scroll must never snap downward opposite to velocity")

        // Dragging in col-2 with downward velocity moves smoothly downward (not snapping straight to minBound).
        col2Drag.updateDrag(atWindowPoint: CGPoint(x: col2Start.x, y: colWindow.bounds.maxY - 4))
        XCTAssertTrue(col2Drag.performAutoScrollStep(dt: 1.0 / 30.0))
        XCTAssertGreaterThan(container.contentOffset.y, straddleOffset)
        XCTAssertLessThan(container.contentOffset.y, straddleOffset + 40, "downward scroll must advance by v*dt")
        col2Drag.cancelDrag()

        // 2) Symmetric: dragging in col-1 with downward velocity (already past col-1's maxBound) must NOT snap upward.
        container.contentOffset.y = straddleOffset
        container.setNeedsLayout()
        container.layoutIfNeeded()
        let col1Drag = try XCTUnwrap(col1.textView.blockDragController)
        let col1Start = try blockCenterWindowPoint(in: col1.textView, surface: col1.surface, blockID: "col-1-24")
        XCTAssertTrue(col1Drag.beginDrag(blockID: "col-1-24", atWindowPoint: col1Start))
        col1Drag.updateDrag(atWindowPoint: CGPoint(x: col1Start.x, y: colWindow.bounds.maxY - 4))
        XCTAssertFalse(
            col1Drag.performAutoScrollStep(dt: 1.0 / 30.0),
            "downward auto-scroll must not move when already below column maxBound")
        XCTAssertEqual(
            container.contentOffset.y, straddleOffset, accuracy: 0.01,
            "downward auto-scroll must never snap upward opposite to velocity")

        // Dragging in col-1 with upward velocity moves smoothly upward.
        col1Drag.updateDrag(atWindowPoint: CGPoint(x: col1Start.x, y: colWindow.bounds.minY + 4))
        XCTAssertTrue(col1Drag.performAutoScrollStep(dt: 1.0 / 30.0))
        XCTAssertLessThan(container.contentOffset.y, straddleOffset)
        XCTAssertGreaterThan(container.contentOffset.y, straddleOffset - 40, "upward scroll must advance by v*dt")
        col1Drag.cancelDrag()
    }

    /// The body's first character starts where the page's title and subpages do
    /// (`EditorBlockMetrics.gutter`): `UITextView`'s own 5 pt of line fragment padding used to
    /// put every line of the body 5 pt further in than the title above it.
    func testTheBodyTextStartsAtTheHeaderGutter() async throws {
        let harness = try await makeHarness([paragraph("p1", "Left")])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        XCTAssertEqual(
            view.textContainerInset.left + view.textContainer.lineFragmentPadding, EditorBlockMetrics.gutter,
            "the body's text leads where the header's title does")
    }

    /// Regression: `handleView.frame` (and thus its `accessibilityFrame`) must
    /// stay strictly clear of the text leading edge and start-of-text caret
    /// activation point in default-inset documents, columns, narrow-inset
    /// columns, and RTL layouts. Overlapping `textLeadingX` caused
    /// accessibility/XCUITest taps on a single-line column to fall back to the
    /// text view's geometric center below the trailing newline separator.
    func testHandleFrameStaysStrictlyClearOfTextLeadingEdgeAndCaretStartInDocumentColumnAndRTL() async throws {
        // 1) Default-inset LTR document (inset.left = 16, lineFragmentPadding = 0 -> textLeadingX = 16).
        let harness = try await makeHarness([paragraph("p1", "Left")])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)
        let docLeadX = view.textContainerInset.left + view.textContainer.lineFragmentPadding
        XCTAssertLessThan(
            drag.handleView.frame.maxX, docLeadX,
            "handle frame must stay strictly left of the text leading edge")
        let docCaret = view.caretRect(for: view.beginningOfDocument)
        XCTAssertFalse(
            drag.handleView.frame.contains(CGPoint(x: docCaret.midX, y: docCaret.midY)),
            "handle frame must not cover the text view's start-of-text caret / activation point")

        // 2) Default-inset column and narrow-inset column.
        let colHarness = try await makeHarness(state: try columnDoc())
        addTeardownBlock { await colHarness.close() }
        let colSession = try unwrapped(await colHarness.session.openColumn(group: "cl", column: "col-1"))
        addTeardownBlock { await colSession.close().value }
        let colView = colSession.textView
        _ = try mount(colView)
        let colDrag = try XCTUnwrap(colView.blockDragController)
        colSession.input?.focus(at: "c1-a", offset: 0)
        colView.layoutIfNeeded()
        XCTAssertTrue(colDrag.isHandleVisible)
        let colDefaultLeadX = colView.textContainerInset.left + colView.textContainer.lineFragmentPadding
        let colCaret = colView.caretRect(for: colView.beginningOfDocument)
        XCTAssertLessThan(colDrag.handleView.frame.maxX, colDefaultLeadX)
        XCTAssertFalse(
            colDrag.handleView.frame.contains(CGPoint(x: colCaret.midX, y: colCaret.midY)),
            "column handle frame must not cover column 0's start-of-text activation point")

        colView.textContainerInset = UIEdgeInsets(top: 6, left: 4, bottom: 6, right: 4)
        colView.setNeedsLayout()
        colView.layoutIfNeeded()
        let narrowLeadX = colView.textContainerInset.left + colView.textContainer.lineFragmentPadding
        XCTAssertTrue(colDrag.isHandleVisible)
        XCTAssertLessThan(
            colDrag.handleView.frame.maxX, narrowLeadX,
            "narrow-inset column handle frame must clamp strictly left of textLeadingX")

        // 3) Default-inset RTL document (inset.right = 16, lineFragmentPadding = 5).
        view.semanticContentAttribute = .forceRightToLeft
        view.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        view.setNeedsLayout()
        view.layoutIfNeeded()
        drag.layoutHandle()
        let rtlLeadX = view.bounds.width - view.textContainerInset.right - view.textContainer.lineFragmentPadding
        XCTAssertTrue(drag.isHandleVisible)
        XCTAssertGreaterThan(
            drag.handleView.frame.minX, rtlLeadX,
            "RTL handle frame must stay strictly right of the RTL text leading edge")
    }

    /// Dropping a block while another structural command's barrier is still
    /// active queues the move in FIFO intent order, runs it once the barrier
    /// settles, and re-validates the destination against the settled surface.
    func testDropWhileStructuralBarrierIsActiveQueuesAndReValidatesOnceSettled() async throws {
        let gate = Latch(open: true)
        let harness = try await makeHarness(
            [
                check("c1", "Task item", checked: false),
                paragraph("p1", "First"),
                paragraph("p2", "Second"),
                paragraph("p3", "Third"),
            ],
            hooks: .init(beforeMessage: { _ in await gate.passing() }))
        addTeardownBlock {
            gate.open()
            await harness.close()
        }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)
        let spy = SpyDragHaptics()
        drag.haptics = spy
        var announcements: [String] = []
        drag.postAnnouncement = { announcements.append($0) }

        // Part A: Active structural barrier (checkbox toggle) while dropping `p1` after `p2`.
        let p1Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p1")
        let p3Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p3")
        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Pt.x, y: p3Pt.y - 4))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p2"), depth: 0))

        gate.close()
        XCTAssertTrue(
            harness.input.toggleCheckbox(blockID: "c1"), "checkbox toggle opens an active structural barrier")
        XCTAssertTrue(drag.endDrag(), "drop while barrier is active must be queued rather than silently discarded")
        XCTAssertFalse(drag.isDragging)
        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["c1", "p1", "p2", "p3"])
        XCTAssertEqual(spy.drops, 0, "drop haptic waits until the queued move actually settles")
        XCTAssertTrue(announcements.isEmpty)

        gate.open()
        await harness.settle()

        let checkedProp = harness.session.surface.blocks.first { $0.id == "c1" }?.props.last { $0.key == "checked" }
        XCTAssertEqual(checkedProp?.value, .bool(true), "first structural barrier still applies")
        XCTAssertEqual(
            harness.session.surface.blocks.map(\.id), ["c1", "p2", "p1", "p3"],
            "queued drop runs once the active barrier settles")
        XCTAssertEqual(spy.drops, 1)
        XCTAssertEqual(announcements, ["Moved after Second"])

        // One undo reverses the queued move while keeping the earlier checkbox toggle.
        XCTAssertTrue(harness.input.undo())
        await harness.settle()
        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["c1", "p1", "p2", "p3"])

        // Part B: Re-validation rejects a queued drop whose target was deleted by the active barrier.
        spy.drops = 0
        announcements = []
        let p1Again = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p1")
        let p3Again = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p3")
        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Again))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Again.x, y: p3Again.y - 4))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p2"), depth: 0))

        setSelection(harness, NSRange(location: try location(harness.session, "p2", 0), length: 0))
        gate.close()
        XCTAssertTrue(harness.input.performBlockAction(.delete), "delete of p2 opens an active barrier")
        XCTAssertTrue(drag.endDrag(), "drop queues behind the delete barrier")

        gate.open()
        await harness.settle()

        XCTAssertEqual(
            harness.session.surface.blocks.map(\.id), ["c1", "p1", "p3"],
            "queued drop whose target was deleted by the preceding barrier is cleanly refused on re-validation")
        XCTAssertEqual(spy.drops, 0, "rejected queued drop must not fire drop haptic")
        XCTAssertTrue(announcements.isEmpty, "rejected queued drop must not post VoiceOver announcement")
        XCTAssertFalse(harness.input.hasInFlightWork)
    }

    /// Finding 1: VoiceOver drop announcement is built inside `onSettled` from the
    /// settled surface blocks so it matches the final position and reference text
    /// even when a preceding barrier moves, deletes, or edits nearby blocks.
    func testQueuedDropAnnouncementReflectsSettledPositionAndReferenceSummary() async throws {
        let gate = Latch(open: true)
        let harness = try await makeHarness(
            [
                paragraph("p1", "First"),
                paragraph("p2", "Second"),
                paragraph("p3", "Third"),
            ],
            hooks: .init(beforeMessage: { _ in await gate.passing() }))
        addTeardownBlock {
            gate.open()
            await harness.close()
        }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)
        let spy = SpyDragHaptics()
        drag.haptics = spy
        var announcements: [String] = []
        drag.postAnnouncement = { announcements.append($0) }

        // Part A: `p3` is dropped `.before("p1")` while `p1` is first, but a
        // preceding `moveUp` barrier promotes `p2` above `p1` so `p3` lands second.
        let p1Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p1")
        let p3Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p3")
        XCTAssertTrue(drag.beginDrag(blockID: "p3", atWindowPoint: p3Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p3Pt.x, y: p1Pt.y - 8))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .before("p1"), depth: 0))

        setSelection(harness, NSRange(location: try location(harness.session, "p2", 0), length: 0))
        gate.close()
        XCTAssertTrue(harness.input.performBlockAction(.moveUp), "moving p2 up opens a structural barrier")
        XCTAssertTrue(drag.endDrag(), "drop queues behind the moveUp barrier")

        gate.open()
        await harness.settle()

        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["p2", "p3", "p1"])
        XCTAssertEqual(spy.drops, 1)
        XCTAssertEqual(
            announcements, ["Moved before First"],
            "announcement must describe the settled second position, not stale 'Moved to top'")

        // Part B: `p1` is dropped `.before("p2")` (the current top) while a
        // preceding delete barrier removes `p3` below; `p1` genuinely lands first.
        spy.drops = 0
        announcements = []
        let p1Now = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p1")
        let p2Now = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p2")
        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Now))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Now.x, y: p2Now.y - 8))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .before("p2"), depth: 0))

        setSelection(harness, NSRange(location: try location(harness.session, "p3", 0), length: 0))
        gate.close()
        XCTAssertTrue(harness.input.performBlockAction(.delete), "deleting middle block p3 opens a structural barrier")
        XCTAssertTrue(drag.endDrag(), "drop queues behind the delete barrier")

        gate.open()
        await harness.settle()

        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["p1", "p2"])
        XCTAssertEqual(spy.drops, 1)
        XCTAssertEqual(
            announcements, ["Moved to top"],
            "announcement must report 'Moved to top' when the moved block genuinely lands first")

        // Part C: Preceding barrier edits the reference block's text before the queued drop lands.
        let editGate = Latch(open: true)
        let editHarness = try await makeHarness(
            [
                paragraph("a1", "Alpha"),
                paragraph("a2", "Old"),
                paragraph("a3", "Tail"),
                paragraph("a4", "Keep"),
            ],
            hooks: .init(beforeMessage: { _ in await editGate.passing() }))
        addTeardownBlock {
            editGate.open()
            await editHarness.close()
        }
        let editView = editHarness.session.textView
        _ = try mount(editView)
        let editDrag = try XCTUnwrap(editView.blockDragController)
        let editSpy = SpyDragHaptics()
        editDrag.haptics = editSpy
        var editAnnouncements: [String] = []
        editDrag.postAnnouncement = { editAnnouncements.append($0) }

        let a1Pt = try blockCenterWindowPoint(in: editView, surface: editHarness.session.surface, blockID: "a1")
        let a3Pt = try blockCenterWindowPoint(in: editView, surface: editHarness.session.surface, blockID: "a3")
        XCTAssertTrue(editDrag.beginDrag(blockID: "a1", atWindowPoint: a1Pt))
        editDrag.updateDrag(atWindowPoint: CGPoint(x: a1Pt.x, y: a3Pt.y - 4))
        XCTAssertEqual(
            editDrag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("a2"), depth: 0))

        // Multi-block replace across `a2` and `a3` opens a structural barrier that rewrites `a2` to "Renamed".
        let a2Start = try location(editHarness.session, "a2", 0)
        let a3End = try location(editHarness.session, "a3", 4)
        let crossRange = NSRange(location: a2Start, length: a3End - a2Start)
        editGate.close()
        XCTAssertTrue(
            editHarness.input.replace(range: crossRange, with: "Renamed"),
            "cross-block replace opens an active structural barrier")
        XCTAssertTrue(editDrag.endDrag(), "drop queues behind the cross-block replace barrier")

        editGate.open()
        await editHarness.settle()

        XCTAssertEqual(editHarness.session.surface.blocks.map(\.id), ["a2", "a1", "a4"])
        XCTAssertEqual(editSpy.drops, 1)
        XCTAssertEqual(
            editAnnouncements, ["Moved after Renamed"],
            "announcement must use the reference block's settled text rather than pre-barrier text")
    }

    /// Finding 2 (part 1): while a queued or in-flight drag move is pending,
    /// `canReorderBlocks` is false, the handle stays hidden, new drags (handle,
    /// card long-press, hover) cannot begin, and the handle returns once the
    /// move settles (whether applied or rejected).
    func testPendingQueuedMoveHidesHandleBlocksSecondDragAndRestoresHandleOnSettle() async throws {
        let gate = Latch(open: true)
        let harness = try await makeHarness(
            [
                check("c1", "Task", checked: false),
                paragraph("p1", "First"),
                paragraph("p2", "Second"),
                BlockNoteBlock(node: "divider", props: [], runs: [], id: "d1"),
            ],
            hooks: .init(beforeMessage: { _ in await gate.passing() }))
        addTeardownBlock {
            gate.open()
            await harness.close()
        }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)
        let spy = SpyDragHaptics()
        drag.haptics = spy
        var announcements: [String] = []
        drag.postAnnouncement = { announcements.append($0) }

        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(harness.input.canReorderBlocks)
        XCTAssertTrue(drag.isHandleVisible)

        let p1Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p1")
        let p2Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p2")
        let d1Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "d1")
        let d1Local = view.convert(d1Pt, from: nil)
        let p2Local = view.convert(p2Pt, from: nil)

        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Pt))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Pt.x, y: d1Pt.y - 4))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p2"), depth: 0))

        gate.close()
        XCTAssertTrue(harness.input.toggleCheckbox(blockID: "c1"))
        XCTAssertTrue(drag.endDrag())

        // While the queued move is pending, no handle and no second drag may start.
        XCTAssertFalse(harness.input.canReorderBlocks, "queued move must disable canReorderBlocks")
        XCTAssertFalse(drag.isHandleVisible, "handle must remain hidden while a queued move is pending")
        XCTAssertNil(drag.handleBlockID)
        XCTAssertFalse(drag.beginDrag(blockID: "p2", atWindowPoint: p2Pt), "second drag must not start while pending")
        XCTAssertFalse(drag.canBeginCardLongPress(at: d1Local), "card long-press must not start while pending")
        XCTAssertFalse(drag.gestureRecognizerShouldBegin(drag.handleLongPressRecognizer))
        drag.handleHover(at: p2Local)
        XCTAssertFalse(drag.isHandleVisible, "hover must not reveal handle while a queued move is pending")

        gate.open()
        await harness.settle()
        view.layoutIfNeeded()

        XCTAssertTrue(harness.input.canReorderBlocks)
        XCTAssertTrue(drag.isHandleVisible, "handle must reappear once the queued move settles")
        XCTAssertEqual(harness.session.surface.blocks.map(\.id), ["c1", "p2", "p1", "d1"])
        XCTAssertEqual(spy.drops, 1)
        XCTAssertEqual(announcements, ["Moved after Second"])

        // When a queued move settles false (target deleted), the handle still returns.
        spy.drops = 0
        announcements = []
        let p1Again = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p1")
        let c1Pt = try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "c1")
        XCTAssertTrue(drag.beginDrag(blockID: "p1", atWindowPoint: p1Again))
        drag.updateDrag(atWindowPoint: CGPoint(x: p1Again.x, y: c1Pt.y - 6))
        XCTAssertEqual(drag.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .before("c1"), depth: 0))

        setSelection(harness, NSRange(location: try location(harness.session, "c1", 0), length: 0))
        gate.close()
        XCTAssertTrue(harness.input.performBlockAction(.delete))
        XCTAssertTrue(drag.endDrag())
        XCTAssertFalse(harness.input.canReorderBlocks)
        XCTAssertFalse(drag.isHandleVisible)

        gate.open()
        await harness.settle()
        view.layoutIfNeeded()

        XCTAssertTrue(harness.input.canReorderBlocks)
        XCTAssertTrue(drag.isHandleVisible, "handle must reappear after a rejected queued move settles")
        XCTAssertEqual(spy.drops, 0)
        XCTAssertTrue(announcements.isEmpty)
    }

    /// Done makes the page read-only at once. Keys held behind a step that is still in flight were
    /// typed while editing, so they are typed when that step answers instead of being dropped.
    func testKeysHeldWhenEditingEndsAreStillTyped() async throws {
        let (harness, gate) = try await harnessHoldingKeysAtDone {
            // Every kind of held key: text, Return (a step of its own, so the rest waits again), Backspace.
            $0.insertText("!")
            $0.insertText("\n")
            $0.insertText("xy")
            $0.deleteBackward()
        }
        let view = harness.session.textView

        gate.open()
        await harness.settle()

        XCTAssertEqual(texts(harness.session), ["Task", "First!", "x"], "the keys typed before Done are in the page")
        XCTAssertFalse(view.isEditable, "and the page is still read-only")
        XCTAssertNil(harness.input.noticeKey)
        XCTAssertEqual(harness.input.composition.pendingRecoveries.map(\.text), [])
    }

    /// A word the reader selects after Done is not where those keys go: typing them would replace it.
    /// Their text is offered back instead.
    func testAReadersSelectionAfterDoneKeepsHeldKeysOutOfIt() async throws {
        let (harness, gate) = try await harnessHoldingKeysAtDone {
            $0.insertText("!")
            $0.insertText("y")
            $0.deleteBackward()
        }
        let view = harness.session.textView
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 5))

        gate.open()
        await harness.settle()

        XCTAssertEqual(texts(harness.session), ["Task", "First"], "the selected word is untouched")
        XCTAssertEqual(
            harness.input.composition.pendingRecoveries.map(\.text), ["!"], "without the key a held Backspace took back"
        )
        XCTAssertFalse(view.isEditable)
    }

    /// Editing again before that step answers is ordinary editing: the keys are typed once and the page
    /// stays editable.
    func testKeysHeldAtDoneAreTypedOnceWhenEditingStartsAgain() async throws {
        let (harness, gate) = try await harnessHoldingKeysAtDone { $0.insertText("!") }
        let view = harness.session.textView
        harness.session.setEditing(true)

        gate.open()
        await harness.settle()

        XCTAssertEqual(texts(harness.session), ["Task", "First!"])
        XCTAssertTrue(view.isEditable)
    }

    /// A step one of those keys takes (the Return here) comes back out of date when a collaborator's
    /// edit lands first. Its retry is typing too: the line is still split, and the next key goes on
    /// the new line, not onto the end of the old one.
    func testAStepAHeldKeyTookIsRetriedAfterDone() async throws {
        let (harness, gate) = try await harnessHoldingKeysAtDone {
            $0.insertText("!")
            $0.insertText("\n")
            $0.insertText("x")
        }
        // Queued behind the checkbox, so the replica takes it before the keys the replay posts.
        let peer = try makeDoc(heldKeysBlocks(), clientID: 2)
        defer { peer.destroy() }
        let edit = try BlockNoteWriter(doc: peer).replaceText(block: "c1", range: 0..<0, with: "Peer ")
        XCTAssertEqual(harness.session.replica?.mailbox.post(.integrate(edit, reply: nil)), true)
        var outOfDate = 0
        harness.session.onDelivery = { if case .stale? = $0.result { outOfDate += 1 } }

        gate.open()
        await harness.settle()

        XCTAssertEqual(outOfDate, 1, "the Return's step was answered as out of date")
        XCTAssertEqual(texts(harness.session), ["Peer Task", "First!", "x"])
        XCTAssertFalse(harness.session.textView.isEditable)
        XCTAssertNil(harness.input.noticeKey)
    }

    /// The same for the step that was in flight when Done was tapped, with no key held behind it.
    func testAStepInFlightAtDoneIsRetriedAfterDone() async throws {
        let gate = Latch(open: true)
        let harness = try await makeHarness(
            heldKeysBlocks(), hooks: .init(beforeMessage: { _ in await gate.passing() }))
        addTeardownBlock {
            gate.open()
            await harness.close()
        }
        let view = harness.session.textView
        _ = try mount(view)
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 5), length: 0))
        gate.close()
        // The collaborator's edit is queued first, so the Return behind it is answered as out of date.
        let peer = try makeDoc(heldKeysBlocks(), clientID: 2)
        defer { peer.destroy() }
        let edit = try BlockNoteWriter(doc: peer).replaceText(block: "c1", range: 0..<0, with: "Peer ")
        XCTAssertEqual(harness.session.replica?.mailbox.post(.integrate(edit, reply: nil)), true)
        view.insertText("\n")
        harness.session.setEditing(false)
        var outOfDate = 0
        harness.session.onDelivery = { if case .stale? = $0.result { outOfDate += 1 } }

        gate.open()
        await harness.settle()

        XCTAssertEqual(outOfDate, 1, "the Return's step was answered as out of date")
        XCTAssertEqual(texts(harness.session), ["Peer Task", "First", ""])
        XCTAssertFalse(view.isEditable)
        XCTAssertNil(harness.input.noticeKey)
    }

    private func heldKeysBlocks() -> [BlockNoteBlock] {
        [check("c1", "Task", checked: false), paragraph("p1", "First")]
    }

    /// A page with the caret at the end of "First", `keys` held behind a checkbox toggle that waits on
    /// the returned gate, and Done tapped.
    private func harnessHoldingKeysAtDone(_ keys: (NativeTextView) -> Void) async throws -> (Harness, Latch) {
        let gate = Latch(open: true)
        let harness = try await makeHarness(
            heldKeysBlocks(), hooks: .init(beforeMessage: { _ in await gate.passing() }))
        addTeardownBlock {
            gate.open()
            await harness.close()
        }
        let view = harness.session.textView
        _ = try mount(view)
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 5), length: 0))
        gate.close()
        XCTAssertTrue(harness.input.toggleCheckbox(blockID: "c1"))
        keys(view)
        XCTAssertEqual(texts(harness.session), ["Task", "First"], "the keys wait behind the checkbox")
        XCTAssertTrue(harness.input.hasInFlightWork)
        XCTAssertNil(harness.input.noticeKey, "held, not refused")
        harness.session.setEditing(false)
        XCTAssertFalse(view.isEditable, "Done is immediate")
        return (harness, gate)
    }

    /// Finding 2 (part 2): `endEditingMode()` drops queued `.moveBlock` intents
    /// while preserving held typing keys, and `onSettled` suppresses haptic and
    /// VoiceOver feedback if editing ended or the controller was torn down.
    func testEndEditingModeDropsQueuedMovesPreservesHeldKeysAndSuppressesFeedback() async throws {
        // Part A: `endEditingMode()` drops queued `.moveBlock` while preserving held keys.
        let gateA = Latch(open: true)
        let harnessA = try await makeHarness(
            [
                check("c1", "Task", checked: false),
                paragraph("p1", "First"),
                paragraph("p2", "Second"),
                paragraph("p3", "Third"),
            ],
            hooks: .init(beforeMessage: { _ in await gateA.passing() }))
        addTeardownBlock {
            gateA.open()
            await harnessA.close()
        }
        let viewA = harnessA.session.textView
        _ = try mount(viewA)
        let dragA = try XCTUnwrap(viewA.blockDragController)
        let spyA = SpyDragHaptics()
        dragA.haptics = spyA
        var announcementsA: [String] = []
        dragA.postAnnouncement = { announcementsA.append($0) }

        let p1Pt = try blockCenterWindowPoint(in: viewA, surface: harnessA.session.surface, blockID: "p1")
        let p3Pt = try blockCenterWindowPoint(in: viewA, surface: harnessA.session.surface, blockID: "p3")
        XCTAssertTrue(dragA.beginDrag(blockID: "p1", atWindowPoint: p1Pt))
        dragA.updateDrag(atWindowPoint: CGPoint(x: p1Pt.x, y: p3Pt.y - 4))
        XCTAssertEqual(dragA.currentCandidate?.dropTarget, NativeBlockDropTarget(destination: .after("p2"), depth: 0))

        let p3End = try location(harnessA.session, "p3", 5)
        setSelection(harnessA, NSRange(location: p3End, length: 0))
        gateA.close()
        XCTAssertTrue(harnessA.input.toggleCheckbox(blockID: "c1"))
        XCTAssertTrue(dragA.endDrag(), "drop queues behind checkbox barrier")
        // Also hold a typing key behind the same barrier.
        _ = harnessA.input.textView(viewA, shouldChangeTextIn: viewA.selectedRange, replacementText: "!")

        // Exit editing mode, then re-enable `isEditable` before opening the gate so
        // only dropping the `.moveBlock` intent in `endEditingMode()` stops the move
        // while allowing the preserved held key to replay.
        viewA.isEditable = false
        harnessA.input.endEditingMode()
        XCTAssertFalse(harnessA.input.canReorderBlocks)
        viewA.isEditable = true
        XCTAssertTrue(harnessA.input.canReorderBlocks, "queued move must already be cleared on endEditingMode")

        gateA.open()
        await harnessA.settle()

        XCTAssertEqual(
            harnessA.session.surface.blocks.map(\.id), ["c1", "p1", "p2", "p3"],
            "abandoned queued drop must not apply after endEditingMode()")
        let p3Text = harnessA.session.surface.blocks.first { $0.id == "p3" }?.runs.map(\.text).joined()
        XCTAssertEqual(p3Text, "Third!", "held typing keys must remain preserved across endEditingMode()")
        XCTAssertEqual(spyA.drops, 0)
        XCTAssertTrue(announcementsA.isEmpty)

        // Part B: An already-in-flight `.moveBlock` barrier settling after leaving editing mode fires no feedback.
        let gateB = Latch(open: true)
        let harnessB = try await makeHarness(
            [paragraph("p1", "First"), paragraph("p2", "Second"), paragraph("p3", "Third")],
            hooks: .init(beforeMessage: { _ in await gateB.passing() }))
        addTeardownBlock {
            gateB.open()
            await harnessB.close()
        }
        let viewB = harnessB.session.textView
        _ = try mount(viewB)
        let dragB = try XCTUnwrap(viewB.blockDragController)
        let spyB = SpyDragHaptics()
        dragB.haptics = spyB
        var announcementsB: [String] = []
        dragB.postAnnouncement = { announcementsB.append($0) }

        let b1Pt = try blockCenterWindowPoint(in: viewB, surface: harnessB.session.surface, blockID: "p1")
        let b3Pt = try blockCenterWindowPoint(in: viewB, surface: harnessB.session.surface, blockID: "p3")
        XCTAssertTrue(dragB.beginDrag(blockID: "p1", atWindowPoint: b1Pt))
        dragB.updateDrag(atWindowPoint: CGPoint(x: b1Pt.x, y: b3Pt.y - 4))
        gateB.close()
        XCTAssertTrue(dragB.endDrag(), "move posts directly as an in-flight barrier")

        viewB.isEditable = false
        harnessB.input.endEditingMode()

        gateB.open()
        await harnessB.settle()

        XCTAssertEqual(spyB.drops, 0, "no drop haptic after editing mode ended")
        XCTAssertTrue(announcementsB.isEmpty, "no VoiceOver announcement after editing mode ended")
        XCTAssertFalse(dragB.isHandleVisible)

        // Part C: An already-in-flight `.moveBlock` barrier settling after `tearDown()` fires no feedback.
        let gateC = Latch(open: true)
        let harnessC = try await makeHarness(
            [paragraph("p1", "First"), paragraph("p2", "Second"), paragraph("p3", "Third")],
            hooks: .init(beforeMessage: { _ in await gateC.passing() }))
        addTeardownBlock {
            gateC.open()
            await harnessC.close()
        }
        let viewC = harnessC.session.textView
        _ = try mount(viewC)
        let dragC = try XCTUnwrap(viewC.blockDragController)
        let spyC = SpyDragHaptics()
        dragC.haptics = spyC
        var announcementsC: [String] = []
        dragC.postAnnouncement = { announcementsC.append($0) }

        let c1Pt = try blockCenterWindowPoint(in: viewC, surface: harnessC.session.surface, blockID: "p1")
        let c3Pt = try blockCenterWindowPoint(in: viewC, surface: harnessC.session.surface, blockID: "p3")
        XCTAssertTrue(dragC.beginDrag(blockID: "p1", atWindowPoint: c1Pt))
        dragC.updateDrag(atWindowPoint: CGPoint(x: c1Pt.x, y: c3Pt.y - 4))
        gateC.close()
        XCTAssertTrue(dragC.endDrag())

        dragC.tearDown()

        gateC.open()
        await harnessC.settle()

        XCTAssertEqual(spyC.drops, 0, "no drop haptic after controller teardown")
        XCTAssertTrue(announcementsC.isEmpty, "no VoiceOver announcement after controller teardown")
        XCTAssertFalse(dragC.isHandleVisible, "teardown must keep handle hidden when move settles")
    }

    /// The checkbox stands inside the leading 44 pt: a slow press on it still ticks the item.
    func testHoldingACheckboxDoesNotStartADrag() async throws {
        try XCTSkipIf(DocsPlatform.isMac)
        let harness = try await makeHarness([check("c1", "Buy milk"), paragraph("p2", "Below")])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)
        setSelection(harness, NSRange(location: try location(harness.session, "c1", 0), length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)

        let y = drag.handleView.frame.midY
        XCTAssertTrue(view.hitTest(CGPoint(x: 28, y: y), with: nil) is UIControl)
        XCTAssertFalse(drag.canBeginHandleLongPress(at: CGPoint(x: 28, y: y)))
        XCTAssertTrue(
            drag.canBeginHandleLongPress(at: CGPoint(x: drag.handleView.frame.midX, y: y)), "the handle itself")
    }

    func testTouchHandleHoldZoneSpans44ptFromLeadingEdgeInLTRAndRTLWhilePreservingTapsScrollAndMac() async throws {
        let harness = try await makeHarness([
            paragraph("p1", "First paragraph with enough letters to overlap"),
            paragraph("p2", "Second paragraph below"),
        ])
        addTeardownBlock { await harness.close() }
        let view = harness.session.textView
        _ = try mount(view)
        let drag = try XCTUnwrap(view.blockDragController)
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 0), length: 0))
        view.layoutIfNeeded()
        XCTAssertTrue(drag.isHandleVisible)

        let midY = drag.handleView.frame.midY
        let textLeadX = view.textContainerInset.left + view.textContainer.lineFragmentPadding

        // Quick taps at the start of the line still hit the text view (not handleView).
        XCTAssertTrue(view.hitTest(CGPoint(x: textLeadX, y: midY), with: nil) !== drag.handleView)
        XCTAssertTrue(view.hitTest(CGPoint(x: textLeadX + 8, y: midY), with: nil) !== drag.handleView)

        if !DocsPlatform.isMac {
            XCTAssertTrue(drag.handleLongPressRecognizer.view === view)
            // Every whole point across the leading 44 pt on the handle's line starts a hold-drag.
            for x in stride(from: CGFloat(0), to: DocsSpacing.rowMinHeight, by: 1) {
                XCTAssertTrue(
                    drag.canBeginHandleLongPress(at: CGPoint(x: x, y: midY)),
                    "x=\(x) must lie inside the 44 pt leading hold zone")
            }
            XCTAssertFalse(
                drag.canBeginHandleLongPress(at: CGPoint(x: DocsSpacing.rowMinHeight, y: midY)),
                "points past 44 pt must leave normal text selection untouched")
            XCTAssertFalse(
                drag.canBeginHandleLongPress(at: CGPoint(x: 80, y: midY)),
                "mid-line long press must not start a block drag")
            // A different paragraph's line is outside the handle's vertical band.
            let p2Center = view.convert(
                try blockCenterWindowPoint(in: view, surface: harness.session.surface, blockID: "p2"), from: nil)
            XCTAssertFalse(drag.canBeginHandleLongPress(at: CGPoint(x: 20, y: p2Center.y)))

            // A touch the hold did not take never makes the text view's own recognizers wait.
            XCTAssertFalse(drag.handleLongPressRecognizer.delaysTouchesEnded)
            let textLongPress = UILongPressGestureRecognizer()
            view.addGestureRecognizer(textLongPress)
            let tap = UITapGestureRecognizer()
            view.addGestureRecognizer(tap)
            XCTAssertFalse(
                drag.gestureRecognizer(drag.handleLongPressRecognizer, shouldBeRequiredToFailBy: textLongPress))
            XCTAssertFalse(
                drag.gestureRecognizer(
                    drag.handleLongPressRecognizer, shouldBeRequiredToFailBy: view.panGestureRecognizer))
            XCTAssertFalse(drag.gestureRecognizer(drag.handleLongPressRecognizer, shouldBeRequiredToFailBy: tap))

            // RTL mirrors the 44 pt hold zone to the trailing (RTL leading) edge.
            view.semanticContentAttribute = .forceRightToLeft
            view.layoutIfNeeded()
            drag.layoutHandle()
            let rtlY = drag.handleView.frame.midY
            XCTAssertTrue(drag.canBeginHandleLongPress(at: CGPoint(x: view.bounds.width - 1, y: rtlY)))
            XCTAssertTrue(
                drag.canBeginHandleLongPress(
                    at: CGPoint(x: view.bounds.width - DocsSpacing.rowMinHeight + 1, y: rtlY)))
            XCTAssertFalse(
                drag.canBeginHandleLongPress(
                    at: CGPoint(x: view.bounds.width - DocsSpacing.rowMinHeight - 1, y: rtlY)))
            view.semanticContentAttribute = .unspecified

            // Respect existing visibility rules: leaving editing mode hides handle and rejects holds.
            view.isEditable = false
            drag.editingModeDidChange()
            XCTAssertFalse(drag.canBeginHandleLongPress(at: CGPoint(x: 20, y: midY)))
            XCTAssertFalse(
                drag.gestureRecognizer(drag.handleLongPressRecognizer, shouldBeRequiredToFailBy: textLongPress))
        }

        // Mac keeps the recognizer on handleView and never widens over the text.
        let macView = NativeTextView(isMac: true)
        let macDrag = try XCTUnwrap(macView.blockDragController)
        XCTAssertTrue(macDrag.handleLongPressRecognizer.view === macDrag.handleView)
        let macTextLongPress = UILongPressGestureRecognizer()
        macView.addGestureRecognizer(macTextLongPress)
        XCTAssertFalse(
            macDrag.gestureRecognizer(macDrag.handleLongPressRecognizer, shouldBeRequiredToFailBy: macTextLongPress))
    }
}

@MainActor
private final class SpyDragHaptics: NativeBlockDragHaptics {
    var prepares = 0
    var lifts = 0
    var selectionTicks = 0
    var drops = 0

    func prepare() { prepares += 1 }
    func lift() { lifts += 1 }
    func targetChanged() { selectionTicks += 1 }
    func drop() { drops += 1 }
}
