import XCTest

@testable import Schrift

/// Input-method composition through `updateComposition`: marked (uncommitted) text may sit in
/// the model for display and layout, but only the commit reaches `markDirty` — and from there
/// the autosave and the draft.
@MainActor
final class EditorViewModelCompositionTests: EditorViewModelTestCase {
    private func makeEditingEnvironment(
        autosaveInterval: Duration = .seconds(10), log: RequestRecorder
    ) async -> (viewModel: EditorViewModel, coordinator: DocumentSaveCoordinator, blockID: UUID) {
        let (viewModel, coordinator, _, _) = makeEnvironment(autosaveInterval: autosaveInterval)
        stubLoadAndSavePipeline(content: "Alpha", log: log, contentStatus: 503)
        await viewModel.load()
        viewModel.startEditing()
        guard let blockID = viewModel.blocks.first?.id else {
            XCTFail("the loaded document must have a block")
            return (viewModel, coordinator, UUID())
        }
        viewModel.focusedBlockID = blockID
        return (viewModel, coordinator, blockID)
    }

    private func compose(
        _ text: String, marked: Bool, in blockID: UUID, of viewModel: EditorViewModel
    ) {
        viewModel.updateComposition(
            blockID: blockID, text: text,
            selection: NSRange(location: (text as NSString).length, length: 0), isMarked: marked)
    }

    // MARK: - Marked text is held

    func testMarkedUpdatesDoNotSaveOrDraft() async {
        let log = RequestRecorder()
        let (viewModel, coordinator, blockID) = await makeEditingEnvironment(log: log)

        compose("Alphaに", marked: true, in: blockID, of: viewModel)
        compose("Alphaにほ", marked: true, in: blockID, of: viewModel)
        viewModel.flushPendingChanges()

        XCTAssertEqual(viewModel.blocks[0].text, "Alphaにほ", "the model holds the marked text for display")
        XCTAssertEqual(viewModel.markedTextBlockID, blockID)
        XCTAssertFalse(viewModel.isDirty)
        XCTAssertNil(coordinator.pendingSave(documentID: documentID))
        XCTAssertNil(coordinator.storedDraft(documentID: documentID), "no draft was written")
        XCTAssertEqual(log.count(ofMethod: "PATCH", urlContaining: "/content/"), 0)
    }

    func testMarkedUpdatesDoNotMarkAClassicDocumentDirty() async {
        let (viewModel, coordinator, blockID) = await makeEditingEnvironment(log: RequestRecorder())

        compose("Alphaに", marked: true, in: blockID, of: viewModel)

        XCTAssertFalse(viewModel.isDirty)
        viewModel.flushPendingChanges()
        XCTAssertNil(coordinator.pendingSave(documentID: documentID))
        XCTAssertNil(coordinator.storedDraft(documentID: documentID))
    }

    /// The text view reports marked text before the characters on the path that does not hand
    /// the composition off, so a plain `updateText` for a marked block is held the same way.
    func testPlainTextEventsForAMarkedBlockAreHeldToo() async {
        let (viewModel, _, blockID) = await makeEditingEnvironment(log: RequestRecorder())

        viewModel.noteMarkedText(true, in: blockID)
        viewModel.updateText(blockID: blockID, text: "Alphaに")

        XCTAssertEqual(viewModel.blocks[0].text, "Alphaに")
        XCTAssertFalse(viewModel.isDirty)

        viewModel.noteMarkedText(false, in: blockID)
        viewModel.updateText(blockID: blockID, text: "Alpha日")

        XCTAssertTrue(viewModel.isDirty, "the commit dirties the document")
    }

    /// An autosave armed by an earlier keystroke fires mid-composition: it must not serialize
    /// the marked characters. The commit then publishes them, and its `markDirty` arms a fresh
    /// 50 ms timer whose flush is the save.
    func testAnAutosaveDuringACompositionDoesNotSaveTheMarkedText() async {
        let log = RequestRecorder()
        let (viewModel, coordinator, blockID) = await makeEditingEnvironment(
            autosaveInterval: .milliseconds(50), log: log)
        viewModel.updateText(blockID: blockID, text: "Alpha!")
        // Sampled before the marked update, so a save the composition itself triggers is counted.
        let contentSavesBeforeComposition = log.count(ofMethod: "PATCH", urlContaining: "/content/")
        compose("Alpha!に", marked: true, in: blockID, of: viewModel)

        await waitAndConfirmNever { coordinator.pendingSave(documentID: self.documentID) != nil }
        XCTAssertTrue(viewModel.isDirty, "the earlier keystroke is still unsaved")
        // The PATCH count is monotonic, so a save that came and went between polls still shows.
        XCTAssertEqual(
            log.count(ofMethod: "PATCH", urlContaining: "/content/"), contentSavesBeforeComposition,
            "no save ran while the text was marked")

        let contentSavesBeforeCommit = log.count(ofMethod: "PATCH", urlContaining: "/content/")
        compose("Alpha!日", marked: false, in: blockID, of: viewModel)
        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "/content/") > contentSavesBeforeCommit
        }

        XCTAssertEqual(coordinator.storedDraft(documentID: documentID)?.markdown.contains("Alpha!日"), true)
    }

    /// The flush itself still runs (background, Done, onDisappear): it saves what was typed
    /// before the composition and leaves the marked characters out of the save and the draft.
    func testFlushDuringACompositionSavesTheCommittedTextOnly() async {
        let (viewModel, coordinator, blockID) = await makeEditingEnvironment(log: RequestRecorder())
        viewModel.updateText(blockID: blockID, text: "Alpha!")
        compose("Alpha!に", marked: true, in: blockID, of: viewModel)
        XCTAssertTrue(viewModel.isDirty)

        viewModel.flushPendingChanges()

        let save = coordinator.pendingSave(documentID: documentID)
        XCTAssertEqual(save?.markdown.contains("Alpha!"), true, "the flush was not skipped")
        XCTAssertEqual(save?.markdown.contains("に"), false, "…but it left the marked characters out")
        let draft = coordinator.storedDraft(documentID: documentID)
        XCTAssertEqual(draft?.markdown.contains("Alpha!"), true)
        XCTAssertEqual(draft?.markdown.contains("に"), false)
        XCTAssertEqual(viewModel.currentMarkdown().contains("に"), false)
        XCTAssertEqual(viewModel.blocks[0].text, "Alpha!に", "the model still holds them for display")
        await waitUntil { coordinator.state(for: self.documentID) != .saving }
    }

    /// Another edit mid-composition (a format change, a checklist toggle) publishes every
    /// block; the composing one goes out with the text it had before the composition.
    func testAnUnrelatedEditDuringACompositionForwardsThePublishedText() async {
        let (viewModel, _, blockID) = await makeEditingEnvironment(log: RequestRecorder())
        compose("Alphaに", marked: true, in: blockID, of: viewModel)

        viewModel.convertBlock(blockID: blockID, to: .checklistItem(checked: false))

        XCTAssertTrue(viewModel.isDirty, "the conversion is an edit")
        XCTAssertEqual(viewModel.publishableBlocks[0].text, "Alpha", "the marked characters did not go out")
        XCTAssertEqual(viewModel.blocks[0].text, "Alphaに", "the model still holds them for display")

        compose("Alphaに", marked: false, in: blockID, of: viewModel)

        XCTAssertNil(viewModel.markedTextBlockID, "the commit settled the composition")
        XCTAssertEqual(viewModel.publishableBlocks[0].text, "Alphaに", "the commit publishes them")
    }

    // MARK: - The commit publishes

    func testCommitMarksAClassicDocumentDirty() async {
        let (viewModel, _, blockID) = await makeEditingEnvironment(log: RequestRecorder())
        compose("Alphaに", marked: true, in: blockID, of: viewModel)
        XCTAssertFalse(viewModel.isDirty)

        compose("Alpha日", marked: false, in: blockID, of: viewModel)

        XCTAssertTrue(viewModel.isDirty)
    }

    func testCommitWithTheLastMarkedTextStillDirtiesAClassicDocument() async {
        let (viewModel, _, blockID) = await makeEditingEnvironment(log: RequestRecorder())
        compose("Alphaに", marked: true, in: blockID, of: viewModel)

        compose("Alphaに", marked: false, in: blockID, of: viewModel)

        XCTAssertTrue(viewModel.isDirty)
    }

    /// A composition that ends where nothing changed (no marked text was ever written) is not
    /// an edit.
    func testAnUnmarkWithoutAnyMarkedChangePublishesNothing() async {
        let (viewModel, _, blockID) = await makeEditingEnvironment(log: RequestRecorder())

        compose("Alpha", marked: true, in: blockID, of: viewModel)
        compose("Alpha", marked: false, in: blockID, of: viewModel)

        XCTAssertFalse(viewModel.isDirty)
    }

    /// A selection-only unmark has no text event to publish the held characters, so the
    /// composition settles on the next main-actor turn and the held text lands in `blocks`.
    func testAnUnmarkReportedBySelectionAloneStillPublishes() async {
        let (viewModel, _, blockID) = await makeEditingEnvironment(log: RequestRecorder())
        compose("Alphaに", marked: true, in: blockID, of: viewModel)

        viewModel.noteMarkedText(false, in: blockID)

        await waitUntil { viewModel.isDirty }
        XCTAssertNil(viewModel.markedTextBlockID, "the composition settled")
        XCTAssertEqual(viewModel.blocks[0].text, "Alphaに", "the held text landed in the model")
    }

    /// Done mid-composition: the held text counts as committed, is saved, and no composition
    /// state survives the session.
    func testDoneDuringACompositionSavesTheTextOnAClassicDocument() async {
        let (viewModel, coordinator, blockID) = await makeEditingEnvironment(log: RequestRecorder())
        compose("Alphaに", marked: true, in: blockID, of: viewModel)

        viewModel.finishEditing()

        XCTAssertEqual(coordinator.pendingSave(documentID: documentID)?.markdown.contains("Alphaに"), true)
        XCTAssertNil(viewModel.markedTextBlockID)
        await waitUntil { coordinator.state(for: self.documentID) != .saving }
    }

    /// A stale flag (the block lost focus without an unmark) must not stop the autosave.
    func testALostFocusDoesNotDisableTheAutosave() async {
        let log = RequestRecorder()
        let (viewModel, coordinator, blockID) = await makeEditingEnvironment(
            autosaveInterval: .milliseconds(50), log: log)
        let contentSavesBeforeEdit = log.count(ofMethod: "PATCH", urlContaining: "/content/")
        viewModel.updateText(blockID: blockID, text: "Alpha!")
        compose("Alpha!に", marked: true, in: blockID, of: viewModel)
        viewModel.focusedBlockID = nil

        await waitUntil {
            log.count(ofMethod: "PATCH", urlContaining: "/content/") > contentSavesBeforeEdit
        }
        // Losing focus settles the composition, so the autosave publishes the held characters.
        XCTAssertEqual(coordinator.storedDraft(documentID: documentID)?.markdown.contains("Alpha!に"), true)
    }

    /// The text views moved focus: the composition left behind on the old block is published
    /// now rather than waiting for a timer live editing does not have.
    func testAFocusChangeNotificationPublishesTheLeftBehindComposition() async {
        let (viewModel, _, blockID) = await makeEditingEnvironment(log: RequestRecorder())
        let other = EditorBlock(kind: .paragraph, text: "Beta")
        viewModel.blocks.append(other)
        compose("Alphaに", marked: true, in: blockID, of: viewModel)
        XCTAssertFalse(viewModel.isDirty)
        viewModel.focusedBlockID = other.id

        viewModel.noteFocusChange()

        XCTAssertNil(viewModel.markedTextBlockID, "the composition settled")
        XCTAssertEqual(viewModel.blocks[0].text, "Alphaに", "the held text landed in the model")
        XCTAssertTrue(viewModel.isDirty, "the settled composition is an edit")
    }

    // MARK: - Existing behaviour

    /// A composition that stops a nested link line being one still steps it out past its nested
    /// siblings right away, as before: that is about layout, not publishing.
    func testMarkedTextStillDetachesABlockThatNoLongerNests() {
        let client = DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
        let suiteName = "EditorViewModelCompositionTests.\(UUID().uuidString)"
        draftSuiteNames.append(suiteName)
        let coordinator = DocumentSaveCoordinator(
            client: client, draftStore: signedInDraftStore(UserDefaults(suiteName: suiteName)!),
            backgroundTasks: .noop, sleep: neverSleep)
        let viewModel = EditorViewModel(
            client: client, documentID: documentID, title: "Doc", saveCoordinator: coordinator)
        let parent = EditorBlock(kind: .checklistItem(checked: false), text: "a")
        let linkLine = EditorBlock(kind: .paragraph, text: "[r](https://docs.example.org/media/r.pdf)", indent: 1)
        let photo = EditorBlock(kind: .image(alt: "p", url: "https://docs.example.org/media/p.jpg"), indent: 1)
        viewModel.blocks = [parent, linkLine, photo]
        viewModel.mode = .blocks

        compose("[r](https://docs.example.org/media/r.pdf) に", marked: true, in: linkLine.id, of: viewModel)

        XCTAssertEqual(viewModel.blocks.map(\.id), [parent.id, photo.id, linkLine.id])
        XCTAssertEqual(viewModel.blocks.map(\.indent), [0, 1, 0], "the photo stays under its item")
        XCTAssertFalse(viewModel.isDirty, "…and nothing was published")
    }
}
