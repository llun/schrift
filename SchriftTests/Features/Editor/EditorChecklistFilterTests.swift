import XCTest

@testable import Schrift

@MainActor
final class EditorChecklistFilterTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!
    private var directory: URL!
    private var drafts: PendingDraftStore!
    private var coordinator: DocumentSaveCoordinator!
    private let log = RequestRecorder()

    override func setUp() {
        super.setUp()
        suite = "EditorChecklistFilterTests.\(UUID())"
        defaults = UserDefaults(suiteName: suite)!
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(suite)
    }

    override func tearDown() {
        MockURLProtocol.reset()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: directory)
        coordinator = nil
        super.tearDown()
    }

    private func load(_ markdown: String) async throws -> EditorViewModel {
        let client = DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!,
            session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        SignedInUserStore(userDefaults: defaults).remember(UUID())
        drafts = PendingDraftStore(userDefaults: defaults)
        let cache = DocumentContentCacheStore(directory: directory)
        coordinator = DocumentSaveCoordinator(
            client: client, draftStore: drafts, contentCache: cache,
            createStore: PendingDocumentCreateStore(userDefaults: defaults),
            deleteStore: PendingDocumentDeleteStore(userDefaults: defaults), backgroundTasks: .noop, sleep: neverSleep)
        let model = EditorViewModel(
            client: client, documentID: UUID(uuidString: "11111111-1111-4111-8111-111111111111")!,
            title: "Tasks", saveCoordinator: coordinator,
            contentCache: cache, childrenCache: DocumentChildrenCacheStore(userDefaults: defaults))
        let body = try JSONSerialization.data(withJSONObject: [
            "id": model.documentID.uuidString, "title": "Tasks", "content": markdown,
            "created_at": "2026-10-05T06:00:00Z", "updated_at": "2026-10-05T06:00:00Z",
        ])
        let log = log
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(
                statusCode: 200, headers: [:],
                body: request.url!.path.contains("formatted-content")
                    ? body : Data("{\"count\":0,\"results\":[]}".utf8), error: nil)
        }
        await model.load()
        XCTAssertTrue(model.hasLoadedContent)
        return model
    }

    func testFilterAndUneditedModeSwapsPreserveExactSourceEveryBlockAndNeverSave() async throws {
        // Deliberately noncanonical markdown catches a filter that overwrites rawMarkdown
        // with the reading projection or even the serializer's full-block normalization.
        let source = "- [X] Finished  \r\n- [ ] Next\r\n\r\nParagraph\r\n"
        let model = try await load(source)
        let blocks = model.blocks
        let encoded = BlockNoteYjs.encode(MarkdownYjs.blockNoteBlocks(from: blocks), clientID: 42)
        XCTAssertFalse(model.hidesCompletedChecklistItems)
        for _ in 0..<3 {
            model.setHidesCompletedChecklistItems(true)
            XCTAssertEqual(model.checklistReadingPresentation.hiddenCount, 1)
            XCTAssertEqual(model.blocks, blocks)
            XCTAssertEqual(model.currentMarkdown(), source)
            model.startEditing()
            XCTAssertEqual(model.checklistReadingPresentation.rows.map(\.block), blocks)
            XCTAssertEqual(model.blocks, blocks)
            model.finishEditing()
            XCTAssertEqual(model.checklistReadingPresentation.hiddenCount, 1)
            model.setHidesCompletedChecklistItems(false)
            XCTAssertEqual(model.checklistReadingPresentation.rows.map(\.block), blocks)
        }
        model.flushPendingChanges()
        XCTAssertEqual(model.rawMarkdown, source)
        XCTAssertEqual(BlockNoteYjs.encode(MarkdownYjs.blockNoteBlocks(from: model.blocks), clientID: 42), encoded)
        XCTAssertFalse(model.isDirty)
        XCTAssertNil(drafts.draft(for: model.documentID))
        XCTAssertNil(coordinator.pendingSave(documentID: model.documentID))
        await waitAndConfirmNever { self.log.count(ofMethod: "PATCH", urlContaining: "/documents/") > 0 }
    }

    /// A tick while hiding keeps its row, checked, until the settle finishes; an untick mid-settle
    /// keeps the row for good.
    func testATickWhileHidingSettlesBeforeTheRowHides() async throws {
        let model = try await load("- [ ] First\n- [ ] Second")
        let ids = model.blocks.map(\.id)
        model.setHidesCompletedChecklistItems(true)

        let token = try XCTUnwrap(model.toggleChecklistSettling(blockID: ids[0]))
        XCTAssertEqual(model.blocks[0].kind, .checklistItem(checked: true))
        XCTAssertEqual(model.checklistReadingPresentation.rows.map(\.id), ids)
        XCTAssertEqual(model.checklistReadingPresentation.rows[0].block.kind, .checklistItem(checked: true))
        XCTAssertEqual(model.checklistReadingPresentation.hiddenCount, 0)
        XCTAssertTrue(model.finishChecklistSettling(blockID: ids[0], token: token))
        XCTAssertEqual(model.checklistReadingPresentation.rows.map(\.id), [ids[1]])
        XCTAssertEqual(model.checklistReadingPresentation.hiddenCount, 1)

        // Ticked, then unticked before the beat is over: the row stays and the late finish is a no-op.
        let stale = try XCTUnwrap(model.toggleChecklistSettling(blockID: ids[1]))
        XCTAssertNil(model.toggleChecklistSettling(blockID: ids[1]))
        XCTAssertTrue(model.checklistSettling.isEmpty)
        XCTAssertFalse(model.finishChecklistSettling(blockID: ids[1], token: stale))
        XCTAssertEqual(model.checklistReadingPresentation.rows.map(\.id), [ids[1]])
        XCTAssertEqual(model.blocks[1].kind, .checklistItem(checked: false))

        // The screen going away ends any settle at once.
        _ = try XCTUnwrap(model.toggleChecklistSettling(blockID: ids[1]))
        model.clearChecklistSettling()
        XCTAssertTrue(model.checklistSettling.isEmpty)
        XCTAssertTrue(model.checklistReadingPresentation.rows.isEmpty)
    }

    func testEditingVisibleContentSavesCompletedBlocksInTheirOriginalPositions() async throws {
        let model = try await load("- [x] Finished\n- [ ] Next\n- [x] Also finished")
        let ids = model.blocks.map(\.id)
        model.setHidesCompletedChecklistItems(true)
        model.startEditing(focusing: ids[1])
        model.updateText(blockID: ids[1], text: "Next edited")
        model.finishEditing()
        let expected = "- [x] Finished\n- [ ] Next edited\n- [x] Also finished\n"
        XCTAssertEqual(model.blocks.map(\.id), ids)
        XCTAssertEqual(model.rawMarkdown, expected)
        XCTAssertEqual(coordinator.pendingSave(documentID: model.documentID)?.markdown, expected)
        XCTAssertEqual(drafts.draft(for: model.documentID)?.markdown, expected)
        XCTAssertEqual(model.checklistReadingPresentation.rows.map(\.id), [ids[1]])
        model.setHidesCompletedChecklistItems(false)
        XCTAssertEqual(model.checklistReadingPresentation.rows.map(\.id), ids)
    }
}
