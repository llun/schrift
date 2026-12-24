import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import Schrift
@testable import SchriftCore

/// PR13a end to end on a real editor session: the slash menu's media items,
/// the inspector's prop commands and peers' media edits reaching the card.
/// The upload pipeline is `NativeMediaQueueTests` (PR13b).
@MainActor
final class NativeMediaTests: NativeEditingTestCase {
    private nonisolated static let origin = "https://example.test"

    private func seed(_ name: String) throws -> Data {
        let capture = try XCTUnwrap(BlockNoteMediaCaptures.edits.first { $0.name == name }, name)
        return try XCTUnwrap(Data(base64Encoded: capture.seed))
    }

    private func xml(_ harness: Harness) async -> String {
        await harness.session.replicaDoc { YXMLString.fragment($0) } ?? ""
    }

    private func props(_ harness: Harness, _ id: String) throws -> [ProjectedProp] {
        try XCTUnwrap(harness.session.surface.blocks.first { $0.id == id }).props
    }

    // MARK: - Slash menu and inspector commands

    /// "/image" in an empty paragraph makes it an empty image block in place
    /// (the web's `insertOrUpdateBlockForSlashMenu`), one command, and asks
    /// for its inspector.
    func testTheImageSlashItemMakesAnEmptyImageAndRequestsItsInspector() async throws {
        let harness = try await makeHarness(state: try seed("imageSlashEmpty"))
        addTeardownBlock { await harness.close() }
        XCTAssertTrue(harness.session.canType)
        setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 0))
        for key in ["/", "i", "m"] { harness.view.insertText(key) }
        await harness.settle()
        XCTAssertNotNil(harness.input.slashMenuQuery)
        let item = try XCTUnwrap(NativeInputCoordinator.slashItems.first { $0.id == "mediaImage" })
        let applied = await harness.run { harness.input.applySlashItem(item) }
        XCTAssertTrue(applied)
        XCTAssertEqual(harness.input.requestedMedia, "q")
        XCTAssertEqual(harness.session.surface.blocks.map(\.node), ["paragraph", "image", "paragraph"])
        let capture = try XCTUnwrap(BlockNoteMediaCaptures.edits.first { $0.name == "imageSlashEmpty" })
        let written = await xml(harness)
        XCTAssertEqual(written, capture.xml)
        try await assertConsistent(harness, localCommands: 4)
    }

    /// From a paragraph with text the block goes after it; the last root
    /// block gets the web's trailing paragraph, and the caret goes there.
    func testTheFileSlashItemAfterTextAddsTheTrailingParagraph() async throws {
        let harness = try await makeHarness([paragraph("lead", "Notes"), paragraph("q", "Later")])
        addTeardownBlock { await harness.close() }
        setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 0))
        for key in ["/", "f"] { harness.view.insertText(key) }
        await harness.settle()
        let item = try XCTUnwrap(NativeInputCoordinator.slashItems.first { $0.id == "mediaFile" })
        let applied = await harness.run { harness.input.applySlashItem(item) }
        XCTAssertTrue(applied)
        let blocks = harness.session.surface.blocks
        XCTAssertEqual(blocks.map(\.node), ["paragraph", "paragraph", "file", "paragraph"])
        XCTAssertEqual(blocks[1].runs.map(\.text).joined(), "Later", "the query went, the text stayed")
        XCTAssertEqual(harness.input.requestedMedia, blocks[2].id)
        XCTAssertTrue(blocks[3].runs.allSatisfy(\.text.isEmpty))
        XCTAssertEqual(harness.view.selectedRange.location, try location(harness.session, blocks[3].id, 0))
        try await assertConsistent(harness, localCommands: 3)
    }

    /// A nested paragraph keeps its "/query": the slash item is refused (a
    /// media block below the root has no shadow) and nothing is written.
    func testTheSlashItemIsRefusedInANestedParagraph() async throws {
        let parent = BlockNoteBlock(
            node: "bulletListItem", props: paragraph("x", "").props, runs: [InlineRun("Parent")], id: "parent",
            children: [paragraph("q", "")])
        let harness = try await makeHarness([parent, paragraph("tail", "After")])
        addTeardownBlock { await harness.close() }
        setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 0))
        for key in ["/", "i"] { harness.view.insertText(key) }
        await harness.settle()
        let item = try XCTUnwrap(NativeInputCoordinator.slashItems.first { $0.id == "mediaImage" })
        _ = await harness.run { harness.input.applySlashItem(item) }
        await harness.settle()
        XCTAssertEqual(harness.session.surface.blocks.map(\.node), ["bulletListItem", "paragraph", "paragraph"])
        let written = await xml(harness)
        XCTAssertFalse(written.contains("<image"))
        try await assertConsistent(harness, localCommands: 2)
    }

    // MARK: - The formatting bar's Attach menu

    /// The Attach choice from a paragraph with text: the block goes after it
    /// (there is no "/query" to consume), the last root block gets the web's
    /// trailing paragraph, and the new block's inspector is requested.
    func testInsertMediaBlockAfterANonEmptyParagraphInsertsAfterItAndRequestsItsInspector() async throws {
        let harness = try await makeHarness([paragraph("lead", "Notes"), paragraph("q", "Later")])
        addTeardownBlock { await harness.close() }
        setSelection(harness, NSRange(location: try location(harness.session, "q", 2), length: 0))
        XCTAssertTrue(harness.input.canInsertMediaBlock)
        let applied = await harness.run { harness.input.insertMediaBlock(node: "pdf") }
        XCTAssertTrue(applied)
        let blocks = harness.session.surface.blocks
        XCTAssertEqual(blocks.map(\.node), ["paragraph", "paragraph", "pdf", "paragraph"])
        XCTAssertEqual(blocks[1].runs.map(\.text).joined(), "Later", "the paragraph keeps its text")
        XCTAssertEqual(harness.input.requestedMedia, blocks[2].id)
        XCTAssertEqual(harness.view.selectedRange.location, try location(harness.session, blocks[3].id, 0))
        try await assertConsistent(harness, localCommands: 1)
    }

    /// From an empty paragraph the block takes its place (the same id), as the
    /// slash menu's media items do.
    func testInsertMediaBlockInAnEmptyParagraphReplacesIt() async throws {
        let harness = try await makeHarness([paragraph("lead", "Notes"), paragraph("q", "")])
        addTeardownBlock { await harness.close() }
        setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 0))
        let applied = await harness.run { harness.input.insertMediaBlock(node: "image") }
        XCTAssertTrue(applied)
        let blocks = harness.session.surface.blocks
        XCTAssertEqual(blocks.map(\.node), ["paragraph", "image", "paragraph"])
        XCTAssertEqual(blocks[1].id, "q", "the empty paragraph became the image in place")
        XCTAssertEqual(harness.input.requestedMedia, "q")
        try await assertConsistent(harness, localCommands: 1)
    }

    /// Attach works wherever the caret is: beside a heading, a list item, a quote or code the block
    /// goes after it, and from a nested block after the whole root block, as a paste does.
    func testInsertMediaBlockGoesAfterTheRootBlockTheCaretIsIn() async throws {
        let props = paragraph("x", "").props
        let nested = BlockNoteBlock(
            node: "bulletListItem", props: props, runs: [InlineRun("Parent")], id: "parent",
            children: [paragraph("q", "")])
        let others = ["heading", "checkListItem", "quote", "codeBlock"].map {
            BlockNoteBlock(
                node: $0, props: BlockNoteWriter.propSchemas[$0] ?? props, runs: [InlineRun("Text")], id: "q")
        }
        for block in others + [nested] {
            let harness = try await makeHarness([block, paragraph("tail", "After")])
            addTeardownBlock { await harness.close() }
            setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 0))
            XCTAssertTrue(harness.input.canInsertMediaBlock, block.node)
            let before = harness.session.surface.blocks.map(\.node)
            let applied = await harness.run { harness.input.insertMediaBlock(node: "image") }
            XCTAssertTrue(applied, block.node)
            let blocks = harness.session.surface.blocks
            XCTAssertEqual(blocks.map(\.node), before.dropLast() + ["image", "paragraph"], block.node)
            XCTAssertEqual(blocks.last?.id, "tail")
            XCTAssertEqual(harness.input.requestedMedia, blocks[blocks.count - 2].id, block.node)
            try await assertConsistent(harness, localCommands: 1)
        }
    }

    /// A table cell holds text only, so its editor offers no Attach choice and writes nothing.
    func testInsertMediaBlockIsRefusedInATableCell() async throws {
        let harness = try await makeHarness([paragraph("lead", "Notes")])
        addTeardownBlock { await harness.close() }
        setSelection(harness, NSRange(location: try location(harness.session, "lead", 0), length: 0))
        XCTAssertTrue(harness.input.canInsertMediaBlock)
        harness.input.tableMove = { _ in false }
        XCTAssertFalse(harness.input.canInsertMediaBlock)
        harness.input.tableMove = nil
        harness.input.tableKey = { _ in false }
        XCTAssertFalse(harness.input.canInsertMediaBlock)
        let applied = await harness.run { harness.input.insertMediaBlock(node: "image") }
        XCTAssertFalse(applied)
        try await assertConsistent(harness, localCommands: 0)
    }

    /// A read-only surface offers no Attach choice and writes nothing.
    func testInsertMediaBlockIsRefusedReadOnly() async throws {
        let harness = try await makeHarness([paragraph("lead", "Notes")])
        addTeardownBlock { await harness.close() }
        harness.session.textView.isEditable = false
        setSelection(harness, NSRange(location: try location(harness.session, "lead", 0), length: 0))
        XCTAssertFalse(harness.input.canInsertMediaBlock)
        let applied = await harness.run { harness.input.insertMediaBlock(node: "image") }
        XCTAssertFalse(applied)
        XCTAssertNil(harness.input.requestedMedia)
        XCTAssertEqual(harness.input.noticeKey, .native_editor_input_unavailable, "a refused tap says why")
        try await assertConsistent(harness, localCommands: 0, expectedEditable: false)
    }

    /// Each inspector change is one command; the card's preview follows it,
    /// and an unchanged value writes nothing.
    func testInspectorPropsAreOneCommandEachAndTheCardFollows() async throws {
        let harness = try await makeHarness(state: try seed("imageSetCaption"))
        addTeardownBlock { await harness.close() }
        let caption = ProjectedProp(key: "caption", value: .string("A harbour at dawn"))
        let applied = await harness.run { harness.input.setMediaProps("mx", [caption]) }
        XCTAssertTrue(applied)
        let card = try XCTUnwrap(harness.session.surface.blocks.first { $0.id == "mx" })
        guard case .image(_, let alt, _, _)? = card.preview else {
            return XCTFail("\(String(describing: card.preview))")
        }
        XCTAssertEqual(alt, "A harbour at dawn")
        let width = ProjectedProp(key: "previewWidth", value: .int(320))
        _ = await harness.run { harness.input.setMediaProps("mx", [width]) }
        XCTAssertEqual(MediaBlock.number(try props(harness, "mx").last { $0.key == "previewWidth" }?.value), 320)
        // Unchanged: nothing posted, nothing journaled.
        XCTAssertTrue(harness.input.setMediaProps("mx", [width]))
        _ = await harness.run { harness.input.deleteMedia("mx") }
        XCTAssertNil(harness.session.surface.blocks.first { $0.id == "mx" })
        try await assertConsistent(harness, localCommands: 3)
    }

    /// A peer's caption change reaches the card (the surface re-reads a
    /// block's snapshot, preview included, on a `.props` patch).
    func testAPeersMediaPropChangeRefreshesTheCard() async throws {
        let state = try seed("imageSetCaption")
        let harness = try await makeHarness(state: state)
        addTeardownBlock { await harness.close() }
        let peer = YDoc(clientID: 77, gc: true)
        defer { peer.destroy() }
        try peer.applyUpdate(YUpdateDecoder.decode(state))
        let before = YStateEncoder.encodeStateVector(peer)
        let engine = DocumentEngine(doc: peer, surface: HeadlessSurface())
        _ = try engine.applyStructural(
            NativeEditCommand(
                id: UUID(), baseRevision: engine.revision, blockID: "mx",
                kind: .mediaProps([ProjectedProp(key: "caption", value: .string("From a peer"))])), persist: { _ in })
        engine.detach()
        let vector = try YUpdateDecoder.decodeStateVector(before)
        let update = try YStateEncoder.encodeStateAsUpdate(
            peer, since: Dictionary(vector.map { ($0.client, $0.clock) }, uniquingKeysWith: { $1 }))
        try await harness.session.integrateServerState(update)
        await harness.settle()
        let card = try XCTUnwrap(harness.session.surface.blocks.first { $0.id == "mx" })
        guard case .image(_, let alt, _, _)? = card.preview else {
            return XCTFail("\(String(describing: card.preview))")
        }
        XCTAssertEqual(alt, "From a peer")
        try await assertConsistent(harness, localCommands: 0)
    }

    // MARK: - PR13b.2 Step 3: Batch media insertion

    /// `.insertMediaBatch(..., .replaceOrAfter)` replaces an empty middle
    /// paragraph with item 0, inserts remaining items after it, places the caret
    /// on the next editable block, and leaves `requestedMedia` unset.
    func testInsertMediaBatchReplacesEmptyParagraphAndDoesNotRequestInspector() async throws {
        let harness = try await makeHarness([
            paragraph("lead", "Before"),
            paragraph("q", ""),
            paragraph("tail", "After"),
        ])
        addTeardownBlock { await harness.close() }

        var delivered: [String]?
        let posted = await harness.run {
            harness.input.insertMediaBatch(
                nodes: ["image", "video", "pdf"], at: "q", placement: .replaceOrAfter
            ) { ids in
                delivered = ids
            }
        }
        XCTAssertTrue(posted)
        let blocks = harness.session.surface.blocks
        XCTAssertEqual(blocks.map(\.node), ["paragraph", "image", "video", "pdf", "paragraph"])
        XCTAssertNil(harness.input.requestedMedia)
        let ids = try XCTUnwrap(delivered)
        XCTAssertEqual(ids.count, 3)
        XCTAssertEqual(ids[0], "q")
        XCTAssertEqual(Array(blocks[1...3].map(\.id)), ids)
        XCTAssertEqual(harness.view.selectedRange.location, try location(harness.session, "tail", 5))
        try await assertConsistent(harness, localCommands: 1)
    }

    /// Non-paragraph and last-block placements: `.before`, `.after` (with one
    /// trailing root paragraph), and non-replacing `.replaceOrAfter` over text.
    func testInsertMediaBatchBeforeAfterNonParagraphAndTrailing() async throws {
        let harness = try await makeHarness([
            paragraph("lead", "Keep me"),
            BlockNoteBlock(node: "divider", props: [], runs: [], id: "div", children: []),
        ])
        addTeardownBlock { await harness.close() }

        // 1. `.replaceOrAfter` over non-empty "lead" keeps "lead" and inserts after it;
        // only contentless "div" follows, so one trailing root paragraph is appended.
        var firstBatch: [String]?
        let ok1 = await harness.run {
            harness.input.insertMediaBatch(nodes: ["image", "file"], at: "lead", placement: .replaceOrAfter) {
                firstBatch = $0
            }
        }
        XCTAssertTrue(ok1)
        let batch1 = try XCTUnwrap(firstBatch)
        XCTAssertEqual(batch1.count, 2)
        XCTAssertFalse(batch1.contains("lead"))
        XCTAssertEqual(
            harness.session.surface.blocks.map(\.node), ["paragraph", "image", "file", "divider", "paragraph"])
        XCTAssertEqual(harness.session.surface.blocks[0].runs.map(\.text).joined(), "Keep me")

        // 2. `.before` non-paragraph "div" inserts before "div" without modifying "div" or adding another paragraph.
        var secondBatch: [String]?
        let ok2 = await harness.run {
            harness.input.insertMediaBatch(nodes: ["audio"], at: "div", placement: .before) {
                secondBatch = $0
            }
        }
        XCTAssertTrue(ok2)
        XCTAssertEqual(secondBatch?.count, 1)
        XCTAssertEqual(
            harness.session.surface.blocks.map(\.node),
            ["paragraph", "image", "file", "audio", "divider", "paragraph"])

        // 3. `.after` the last textless block in another harness appends one trailing paragraph and focuses it at offset 0.
        let tailHarness = try await makeHarness([
            BlockNoteBlock(node: "divider", props: [], runs: [], id: "divLast", children: [])
        ])
        addTeardownBlock { await tailHarness.close() }
        var thirdBatch: [String]?
        let ok3 = await tailHarness.run {
            tailHarness.input.insertMediaBatch(nodes: ["video"], at: "divLast", placement: .after) {
                thirdBatch = $0
            }
        }
        XCTAssertTrue(ok3)
        XCTAssertEqual(thirdBatch?.count, 1)
        let blocks = tailHarness.session.surface.blocks
        XCTAssertEqual(blocks.map(\.node), ["divider", "video", "paragraph"])
        let trailing = try XCTUnwrap(blocks.last)
        XCTAssertEqual(tailHarness.view.selectedRange.location, try location(tailHarness.session, trailing.id, 0))
        XCTAssertNil(tailHarness.input.requestedMedia)
        try await assertConsistent(harness, localCommands: 2)
        try await assertConsistent(tailHarness, localCommands: 1)
    }

    /// Targeting a nested block (`depth > 0`) walks up to its enclosing
    /// depth-0 block and inserts the batch at root without nesting media.
    func testInsertMediaBatchFromNestedBlockWalksUpToDepthZero() async throws {
        let deep = paragraph("grandchild", "")
        let child = BlockNoteBlock(
            node: "bulletListItem", props: paragraph("x", "").props, runs: [InlineRun("Child")], id: "child",
            children: [deep])
        let parent = BlockNoteBlock(
            node: "bulletListItem", props: paragraph("x", "").props, runs: [InlineRun("Parent")], id: "parent",
            children: [child])
        let harness = try await makeHarness([parent])
        addTeardownBlock { await harness.close() }

        var inserted: [String]?
        let ok = await harness.run {
            harness.input.insertMediaBatch(nodes: ["image", "video"], at: "grandchild", placement: .replaceOrAfter) {
                inserted = $0
            }
        }
        XCTAssertTrue(ok)
        let ids = try XCTUnwrap(inserted)
        XCTAssertEqual(ids.count, 2)
        XCTAssertFalse(ids.contains("grandchild"))
        XCTAssertFalse(ids.contains("parent"))
        let blocks = harness.session.surface.blocks
        // Top-level blocks: parent, child, grandchild (depth 0, 1, 2), then two depth-0 media blocks + trailing paragraph.
        XCTAssertEqual(
            blocks.map(\.node), ["bulletListItem", "bulletListItem", "paragraph", "image", "video", "paragraph"])
        XCTAssertEqual(blocks[3].id, ids[0])
        XCTAssertEqual(blocks[4].id, ids[1])
        let written = await xml(harness)
        XCTAssertTrue(written.contains(#"<blockcontainer id="\#(ids[0])">"#))
        XCTAssertTrue(written.contains(#"<blockcontainer id="\#(ids[1])">"#))
        try await assertConsistent(harness, localCommands: 1)
    }

    // MARK: - The Attach menu's Photos & videos pick

    /// A mixed pick inserts one block per item, in pick order (an image for a
    /// photo, a video for a movie), and starts one upload per block, each named
    /// for the item that went into it.
    func testAPickedBatchInsertsOneBlockPerItemInOrderAndStartsEachUpload() async throws {
        let harness = try await makeHarness([paragraph("lead", "Notes"), paragraph("q", "")])
        addTeardownBlock { await harness.close() }
        let uploads = try makeUploads(harness)
        harness.input.mediaUploads = uploads
        setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 0))

        // Held at the gate so every block is still preparing when the batch settles.
        let gate = Latch()
        let photo = testJPEGDataWithGPSMetadata(width: 8, height: 8)
        let movie = try await testMOVDataWithLocationAndDeviceMetadata()
        let heldPhoto: NativeMediaUploads.Source = .photo {
            await gate.passing()
            return photo
        }
        let heldClipA: NativeMediaUploads.Source = .file {
            await gate.passing()
            return PreparedAttachmentFile(fileName: "clipA.mov", contentType: "video/quicktime", data: movie)
        }
        let heldClipB: NativeMediaUploads.Source = .file {
            await gate.passing()
            return PreparedAttachmentFile(fileName: "clipB.mov", contentType: "video/quicktime", data: movie)
        }
        let picked: [(node: String, source: NativeMediaUploads.Source)] = [
            ("image", heldPhoto), ("video", heldClipA), ("video", heldClipB),
        ]
        let posted = await harness.run { harness.input.insertPickedMedia(picked) }
        XCTAssertTrue(posted)
        let blocks = harness.session.surface.blocks
        XCTAssertEqual(blocks.map(\.node), ["paragraph", "image", "video", "video", "paragraph"])
        XCTAssertEqual(blocks[1].id, "q", "the empty paragraph became the first item in place")
        XCTAssertEqual(uploads.preparing, Set(blocks[1...3].map(\.id)), "one upload per block")
        gate.open()
        await waitUntil { uploads.preparing.isEmpty }
        // Each block's queued upload is named for the item that went into it: a
        // reversed batch would put clipB in the image block.
        XCTAssertEqual(uploads.record(blocks[1].id)?.native?.fileName, "photo.jpg")
        XCTAssertEqual(uploads.record(blocks[2].id)?.native?.fileName, "clipA.mov")
        XCTAssertEqual(uploads.record(blocks[3].id)?.native?.fileName, "clipB.mov")
        try await assertConsistent(harness, localCommands: 1)
    }

    /// Photos picked with a list item's text selected go after it, and the text stays.
    func testInsertPickedMediaWithASelectionInAListItemGoesAfterIt() async throws {
        let item = BlockNoteBlock(
            node: "bulletListItem", props: paragraph("x", "").props, runs: [InlineRun("Milk")], id: "q")
        let harness = try await makeHarness([item, paragraph("tail", "After")])
        addTeardownBlock { await harness.close() }
        harness.input.mediaUploads = try makeUploads(harness)
        setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 4))
        XCTAssertTrue(harness.input.canInsertMediaBlock)
        let posted = await harness.run { harness.input.insertPickedMedia([("image", .photo { nil })]) }
        XCTAssertTrue(posted)
        let blocks = harness.session.surface.blocks
        XCTAssertEqual(blocks.map(\.node), ["bulletListItem", "image", "paragraph"])
        XCTAssertEqual(blocks[0].runs.map(\.text).joined(), "Milk")
        try await assertConsistent(harness, localCommands: 1)
    }

    /// A picked item is a video only when it offers a movie type and no image
    /// type: a Live Photo, which lists both, stays a photo.
    func testAPickedItemIsAVideoOnlyWithoutAnImageType() {
        XCTAssertEqual(NativeFormattingBar.pickedNode(for: [.quickTimeMovie]), "video")
        XCTAssertEqual(NativeFormattingBar.pickedNode(for: [.mpeg4Movie]), "video")
        XCTAssertEqual(NativeFormattingBar.pickedNode(for: [.livePhoto, .heic, .quickTimeMovie]), "image")
        XCTAssertEqual(NativeFormattingBar.pickedNode(for: [.heic, .jpeg]), "image")
        XCTAssertEqual(NativeFormattingBar.pickedNode(for: [.gif]), "image")
        XCTAssertEqual(NativeFormattingBar.pickedNode(for: []), "image")
    }

    /// A pick while the editor cannot format (a frozen document) is refused with
    /// the input-unavailable notice, not the storage-failure one, and inserts
    /// nothing.
    func testAPickWhileTheEditorCannotFormatSetsTheInputUnavailableNotice() async throws {
        let harness = try await makeHarness([paragraph("lead", "Notes"), paragraph("q", "")])
        addTeardownBlock { await harness.close() }
        let uploads = try makeUploads(harness)
        harness.input.mediaUploads = uploads
        setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 0))
        harness.session.freezeAuthoring()

        let posted = await harness.run {
            harness.input.insertPickedMedia([("image", .photo { nil })])
        }
        XCTAssertFalse(posted)
        XCTAssertEqual(harness.input.noticeKey, .native_editor_input_unavailable)
        XCTAssertEqual(harness.session.surface.blocks.map(\.node), ["paragraph", "paragraph"])
        XCTAssertTrue(uploads.preparing.isEmpty)
        try await assertConsistent(harness, localCommands: 0, expectedEditable: false)
    }

    /// A cancelled pick settles empty: nothing is inserted and no upload starts.
    func testAnEmptyPickInsertsNothing() async throws {
        let harness = try await makeHarness([paragraph("lead", "Notes"), paragraph("q", "")])
        addTeardownBlock { await harness.close() }
        let uploads = try makeUploads(harness)
        harness.input.mediaUploads = uploads
        setSelection(harness, NSRange(location: try location(harness.session, "q", 0), length: 0))

        let posted = await harness.run { harness.input.insertPickedMedia([]) }
        XCTAssertFalse(posted)
        XCTAssertEqual(harness.session.surface.blocks.map(\.node), ["paragraph", "paragraph"])
        XCTAssertTrue(uploads.preparing.isEmpty)
        try await assertConsistent(harness, localCommands: 0)
    }

    /// The document's uploads over a real coordinator for the harness's scope.
    /// Its `nativeSessions` is nil, so a queued upload waits instead of reaching
    /// the network.
    private func makeUploads(_ harness: Harness) throws -> NativeMediaUploads {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let suite = "NativeMediaPicked.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        SignedInUserStore(userDefaults: defaults).remember(harness.scope.ownerUserID)
        let client = DocsAPIClient(
            baseURL: URL(string: harness.scope.serverOrigin + "/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
        let coordinator = DocumentSaveCoordinator(
            client: client,
            draftStore: PendingDraftStore(userDefaults: defaults, serverOrigin: client.serverOrigin),
            replicaStore: harness.store,
            contentCache: DocumentContentCacheStore(directory: directory.appendingPathComponent("cache")),
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            attachmentStore: PendingAttachmentStore(
                userDefaults: defaults, directory: directory.appendingPathComponent("bytes")),
            listCache: DocumentCacheStore(userDefaults: defaults),
            childrenCache: DocumentChildrenCacheStore(userDefaults: defaults), serverOrigin: client.serverOrigin,
            backgroundTasks: .noop, sleep: neverSleep)
        addTeardownBlock {
            MockURLProtocol.reset()
            try? FileManager.default.removeItem(at: directory)
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        return NativeMediaUploads(scope: harness.scope, queue: coordinator)
    }
}
