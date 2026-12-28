import SwiftUI
import UIKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// PR10b: outline, find and "continue reading" on the native editor, over
/// the classic rules and sheet. Jumps go through generation-safe
/// `NativeBlockHandle`s checked on the replica session, unfold what hides
/// their target and never change content or the selection. Real
/// `NativeTextView`s hosted in windows over restored durable replicas.
@MainActor
final class NativeNavigationTests: NativeEditingTestCase {
    private var defaults: UserDefaults!
    private let suite = "NativeNavigationTests.\(UUID().uuidString)"

    override func setUp() async throws {
        try await super.setUp()
        defaults = UserDefaults(suiteName: suite)
        SignedInUserStore(userDefaults: defaults).remember(UUID())  // positions belong to an account
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    @discardableResult
    private func host(_ view: NativeTextView, width: CGFloat = 390, height: CGFloat = 500) throws -> UIWindow {
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: width, height: height))
        view.frame = window.bounds
        window.addSubview(view)
        window.isHidden = false
        view.layoutIfNeeded()
        return window
    }

    private func long(_ count: Int = 60, headingAt: Int? = 45) -> [BlockNoteBlock] {
        (0..<count).map { index in
            index == headingAt
                ? heading("h\(index)", "Section \(index)")
                : paragraph("p\(index)", "Paragraph \(index) with enough words to wrap onto two lines here.")
        }
    }

    private func id(_ navigation: NativeDocumentNavigation, _ blockID: String) throws -> UUID {
        try XCTUnwrap(navigation.entries.first { $0.value.blockID == blockID }?.key, "\(blockID) is listed")
    }

    /// Content, journal and selection: what a jump must never change.
    private func untouched(_ harness: Harness) async throws -> String {
        let vector = try await unwrapped(
            harness.session.replicaDoc { YStateEncoder.encodeStateVector($0).base64EncodedString() })
        return "\(vector)|\(harness.log.commands.count)|\(texts(harness.session))|\(harness.view.selectedRange)"
    }

    // MARK: - Outline and find

    /// An unfolded iPhone Duo lays the page out with no width while its sidebar slides in. TextKit reads
    /// a container with no width as unlimited and puts text at infinity, which stopped the app.
    func testAPageSqueezedToNoWidthIsLaidOutAgainOnceItHasSome() async throws {
        let harness = try await makeHarness()
        let controller = NativeCanvasViewController(textView: harness.view)
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.updateAccessories(
            header: AnyView(Text("Title")), footer: AnyView(Text("Subpages")), onScrollInteraction: nil)
        controller.view.layoutIfNeeded()
        let measured = [controller.headerMeasureCount, controller.footerMeasureCount]

        for width in [0, 390] as [CGFloat] {
            controller.view.frame.size.width = width
            controller.view.layoutIfNeeded()
            XCTAssertLessThan(harness.view.textContainer.size.width, 390, "laid out at \(width)")
            XCTAssertEqual(
                [controller.headerMeasureCount, controller.footerMeasureCount], measured, "measured at \(width)")
        }

        XCTAssertEqual(harness.view.textContainer.size.width, 390 - 2 * DocsSpacing.spaceBase)
        let layout = try XCTUnwrap(harness.view.textLayoutManager)
        let line = try XCTUnwrap(layout.textLayoutFragment(for: layout.documentRange.location))
        XCTAssertLessThan(line.layoutFragmentFrame.maxX, 390)
        await harness.close()
    }

    /// Native headings are outlined by level and their literal text: `**` and
    /// `#` are characters here, not markdown, and find matches them.
    func testOutlineAndFindReadNativeHeadingsLiterally() async throws {
        let harness = try await makeHarness([
            heading("h1", "Plan **draft** #1"), paragraph("p1", "Body with a needle"), heading("h2", "Next"),
            paragraph("p2", "Another needle"),
        ])
        let navigation = harness.session.navigation
        await navigation.refresh()
        let matches = findMatches(in: navigation.blocks, query: "needle", cardBlockIDs: navigation.cardBlockIDs)
        let outline = buildOutline(blocks: navigation.blocks, matches: matches)
        XCTAssertEqual(outline.map(\.title), ["Plan **draft** #1", "Next"])
        XCTAssertEqual(outline.map(\.matchCount), [1, 1])
        XCTAssertEqual(findMatches(in: navigation.blocks, query: "**draft").first?.blockID, try id(navigation, "h1"))
        await harness.close()
    }

    /// Find covers only what is drawn: a completed item "Hide completed" keeps off the page is
    /// neither counted nor stepped to, at once, also one a folded toggle was already covering.
    func testFindSkipsHiddenCompletedItemsAndFollowsTheToggle() async throws {
        let harness = try await makeHarness([
            check("done", checked: true), check("open", checked: false),
            BlockNoteBlock(
                node: "toggleListItem", props: Self.paragraphProps, runs: [InlineRun("Folded")], id: "t",
                children: [check("inside", checked: true)]),
        ])
        let session = harness.session
        let navigation = session.navigation
        navigation.isOutlinePresented = true
        await navigation.refresh()
        func listed() -> [String?] { navigation.blocks.map { navigation.entries[$0.id]?.blockID } }
        XCTAssertEqual(listed(), ["done", "open", "t", "inside"])

        _ = session.setChecklistPresentation(hidesCompleted: true, settlingIDs: ["done"])
        XCTAssertEqual(listed(), ["done", "open", "t"], "an item still settling is on the page")
        _ = session.setChecklistPresentation(hidesCompleted: true, settlingIDs: [])
        XCTAssertEqual(listed(), ["open", "t"])
        await navigation.refresh()
        XCTAssertEqual(listed(), ["open", "t"])

        _ = session.setChecklistPresentation(hidesCompleted: false, settlingIDs: [])
        XCTAssertEqual(listed(), ["done", "open", "t", "inside"])
        await harness.close()
    }

    /// A heading jump puts it at the top of the view; content, the journal
    /// and the selection stay as they were.
    func testHeadingJumpScrollsWithoutChangingContentOrSelection() async throws {
        let harness = try await makeHarness(long())
        try host(harness.view)
        setSelection(harness, NSRange(location: try location(harness.session, "p2", 3), length: 4))
        await harness.settle()
        let navigation = harness.session.navigation
        await navigation.refresh()
        let before = try await untouched(harness)
        let jumped = await navigation.jump(to: .block(try id(navigation, "h45")))
        XCTAssertTrue(jumped)
        XCTAssertEqual(harness.view.topVisibleBlockID(), "h45")
        await harness.settle()
        let after = try await untouched(harness)
        XCTAssertEqual(after, before)
        let back = await navigation.jump(to: .header)
        XCTAssertTrue(back)
        XCTAssertEqual(harness.view.topVisibleBlockID(), "p0")
        await harness.close()
    }

    /// With VoiceOver running, a deliberate jump moves the selection to the
    /// target block's start and posts `.layoutChanged` to the text view,
    /// without raising the keyboard in reading mode or editing the document.
    func testVoiceOverDeliberateJumpMovesSelectionWithoutRaisingKeyboardOrEditing() async throws {
        let harness = try await makeHarness(long())
        let window = try host(harness.view)
        window.makeKeyAndVisible()
        defer { window.isHidden = true }
        harness.session.setEditing(false)

        let navigation = harness.session.navigation
        await navigation.refresh()
        navigation.voiceOverEnabled = { true }
        var layoutTargets: [ObjectIdentifier?] = []
        navigation.postVoiceOverLayoutChange = { target in
            layoutTargets.append(target.map { ObjectIdentifier($0 as AnyObject) })
        }

        let initialSelection = harness.view.selectedRange
        let initialVector = try await unwrapped(
            harness.session.replicaDoc { YStateEncoder.encodeStateVector($0).base64EncodedString() })

        // Non-deliberate jump (live typing in Find) scrolls without moving VoiceOver or selection.
        let nonDeliberate = await navigation.jump(to: .block(try id(navigation, "h45")), deliberate: false)
        XCTAssertTrue(nonDeliberate)
        XCTAssertEqual(harness.view.selectedRange, initialSelection)
        XCTAssertTrue(layoutTargets.isEmpty)

        // A find step is deliberate, but VoiceOver stays on the sheet's buttons.
        let step = await navigation.jump(to: .block(try id(navigation, "h45")), movesVoiceOver: false)
        XCTAssertTrue(step)
        XCTAssertEqual(harness.view.selectedRange, initialSelection)
        XCTAssertTrue(layoutTargets.isEmpty)

        // Deliberate jump moves selection to target start and posts layoutChanged to the text view.
        let deliberate = await navigation.jump(to: .block(try id(navigation, "h45")), deliberate: true)
        XCTAssertTrue(deliberate)
        XCTAssertEqual(harness.view.topVisibleBlockID(), "h45")
        XCTAssertEqual(
            harness.view.selectedRange, NSRange(location: try location(harness.session, "h45", 0), length: 0))
        XCTAssertEqual(layoutTargets, [ObjectIdentifier(harness.view)])
        XCTAssertFalse(harness.view.isEditable)
        XCTAssertFalse(harness.view.isFirstResponder, "reading-mode jump must not raise the keyboard")
        XCTAssertEqual(harness.log.commands.count, 0, "jump never marks the document edited")
        let afterVector = try await unwrapped(
            harness.session.replicaDoc { YStateEncoder.encodeStateVector($0).base64EncodedString() })
        XCTAssertEqual(afterVector, initialVector)
        await harness.close()
    }

    /// A find match inside a collapsed toggle unfolds it (view state only)
    /// and lands there.
    func testFindJumpIntoFoldedContentRevealsIt() async throws {
        var blocks = long(40, headingAt: nil)
        blocks.insert(
            BlockNoteBlock(
                node: "toggleListItem", props: Self.paragraphProps, runs: [InlineRun("Folded")], id: "t",
                children: [paragraph("c1", "The hidden needle")]), at: 30)
        let harness = try await makeHarness(blocks)
        try host(harness.view)
        XCTAssertTrue(harness.session.surface.isHidden(blockID: "c1"))
        let navigation = harness.session.navigation
        await navigation.refresh()
        let before = try await untouched(harness)
        let match = try XCTUnwrap(findMatches(in: navigation.blocks, query: "hidden needle").first)
        let jumped = await navigation.jump(to: .match(match))
        XCTAssertTrue(jumped)
        XCTAssertTrue(harness.session.surface.isExpanded("t"))
        XCTAssertFalse(harness.session.surface.isHidden(blockID: "c1"))
        XCTAssertEqual(harness.view.topVisibleBlockID(), "c1")
        let after = try await untouched(harness)
        XCTAssertEqual(after, before, "unfolding is view state")
        await harness.close()
    }

    /// A handle read before its block was replaced (a move re-creates the
    /// container) does not jump to the new one; a fresh read does.
    func testAStaleHandleDoesNotJump() async throws {
        let harness = try await makeHarness(long())
        try host(harness.view)
        let navigation = harness.session.navigation
        await navigation.refresh()
        let stale = try id(navigation, "h45")
        setSelection(harness, NSRange(location: try location(harness.session, "h45", 1), length: 0))
        let moved = await harness.run { harness.input.performBlockAction(.moveUp) }
        XCTAssertTrue(moved)
        let jumpedStale = await navigation.jump(to: .block(stale))
        XCTAssertFalse(jumpedStale, "the moved heading is another item now")
        await navigation.refresh()
        XCTAssertEqual(try id(navigation, "h45"), stale, "the sheet's id survives a refresh")
        let jumped = await navigation.jump(to: .block(stale))
        XCTAssertTrue(jumped)
        XCTAssertEqual(harness.view.topVisibleBlockID(), "h45")
        await harness.close()
    }

    /// The outline follows edits: a refresh after a delivered patch, debounced.
    func testTheOutlineFollowsEdits() async throws {
        let harness = try await makeHarness([heading("h1", "Title"), paragraph("p1", "Body")])
        let navigation = harness.session.navigation
        await navigation.refresh()
        navigation.isOutlinePresented = true
        setSelection(harness, NSRange(location: try location(harness.session, "h1", 5), length: 0))
        let typed = await harness.run {
            harness.input.typeKey("!")
            return true
        }
        XCTAssertTrue(typed)
        await waitUntil { buildOutline(blocks: navigation.blocks).map(\.title) == ["Title!"] }
        await harness.close()
    }

    // MARK: - Continue reading

    /// Leaving at a block and reopening lands there again, at phone and
    /// tablet widths; "Back to top" is offered and goes back.
    func testReadingPositionRestoresAtPhoneAndTabletWidths() async throws {
        for width: CGFloat in [390, 1_024] {
            let documentID = UUID()
            let store = ReadingPositionStore(userDefaults: defaults)
            let first = try await makeHarness(long())
            try host(first.view, width: width)
            let leaving = first.session.navigation
            leaving.enableReadingPosition(store: store, serverOrigin: "https://example.test", documentID: documentID)
            await leaving.refresh()
            leaving.restore()
            let jumped = await leaving.jump(to: .block(try id(leaving, "p40")))
            XCTAssertTrue(jumped)
            leaving.persist()
            XCTAssertNotNil(store.position(serverOrigin: "https://example.test", documentID: documentID))
            await first.close()

            let second = try await makeHarness(long())
            try host(second.view, width: width)
            let reopened = second.session.navigation
            reopened.voiceOverEnabled = { false }
            reopened.enableReadingPosition(store: store, serverOrigin: "https://example.test", documentID: documentID)
            await reopened.refresh()
            reopened.restore()
            await waitUntil { second.view.topVisibleBlockID() == "p40" }
            XCTAssertEqual(reopened.reading?.offersBackToTop, true, "width \(width)")
            reopened.backToTop()
            second.view.layoutIfNeeded()
            XCTAssertEqual(second.view.topVisibleBlockID(), "p0")
            XCTAssertEqual(reopened.reading?.offersBackToTop, false)
            await second.close()
        }
    }

    private func check(_ id: String, checked: Bool) -> BlockNoteBlock {
        BlockNoteBlock(
            node: "checkListItem", props: Self.paragraphProps + [("checked", .bool(checked))],
            runs: [InlineRun("Item \(id)")], id: id)
    }

    /// The remembered place is a completed item "Hide completed" keeps off the page: there is
    /// nothing to go back to, now or when the items show again.
    func testAPositionOnAHiddenCompletedItemIsDropped() async throws {
        let blocks =
            long(30, headingAt: nil) + [check("done", checked: true)] + (30..<60).map { paragraph("p\($0)", "x") }
        let documentID = UUID()
        let store = ReadingPositionStore(userDefaults: defaults)
        let first = try await makeHarness(blocks)
        try host(first.view)
        let leaving = first.session.navigation
        leaving.enableReadingPosition(store: store, serverOrigin: "https://example.test", documentID: documentID)
        await leaving.refresh()
        leaving.restore()
        let jumped = await leaving.jump(to: .block(try id(leaving, "done")))
        XCTAssertTrue(jumped)
        leaving.persist()
        XCTAssertNotNil(store.position(serverOrigin: "https://example.test", documentID: documentID))
        await first.close()

        let second = try await makeHarness(blocks)
        addTeardownBlock { await second.close() }
        try host(second.view)
        _ = second.session.setChecklistPresentation(hidesCompleted: true, settlingIDs: [])
        let reopened = second.session.navigation
        reopened.voiceOverEnabled = { false }
        reopened.enableReadingPosition(store: store, serverOrigin: "https://example.test", documentID: documentID)
        await reopened.refresh()
        reopened.restore()

        XCTAssertEqual(reopened.reading?.hasPendingRestoreScroll, false)
        XCTAssertEqual(reopened.reading?.offersBackToTop, false)
        _ = second.session.setChecklistPresentation(hidesCompleted: false, settlingIDs: [])
        second.view.layoutIfNeeded()
        reopened.layoutPassed()
        XCTAssertEqual(reopened.reading?.offersBackToTop, false)
    }

    /// Hosted for real: a page opened from a search result starts at the match, marked, rather than
    /// where it was left; one opened for a word it does not hold is left where it was.
    func testAPageOpenedFromSearchStartsAtItsMatch() async throws {
        for (query, block) in [("needle", "p40"), ("elsewhere", "p0")] {
            var blocks = long()
            blocks[40] = paragraph("p40", "Needle in here")
            let documentID = UUID()
            let store = ReadingPositionStore(userDefaults: defaults)
            let harness = try await makeHarness(blocks)
            harness.session.setEditing(false)
            await harness.settle()
            let navigation = harness.session.navigation
            navigation.voiceOverEnabled = { false }
            await navigation.refresh()
            let left = navigation.blocks[20]
            store.save(
                blockID: left.id, fingerprint: readingPositionFingerprint(of: left), blockIndex: 20,
                serverOrigin: "https://example.test", documentID: documentID)
            let host = UIHostingController(
                rootView: AnyView(
                    NativeEditorView(
                        session: harness.session, title: "List", serverOrigin: "https://example.test",
                        documentID: documentID, readingPositions: store, showsStandaloneChrome: false,
                        externalIsEditing: false, onRequestEdit: {}
                    )
                    .environment(\.documentFindIntent, DocumentFindIntent(query: query))
                    .environment(LocalizationStore(userDefaults: defaults))))
            let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
            window.rootViewController = host
            window.isHidden = false
            await waitUntil(timeout: 5) {
                host.view.layoutIfNeeded()
                return harness.view.topVisibleBlockID() == block
            }
            XCTAssertEqual(harness.view.topVisibleBlockID(), block, query)
            XCTAssertEqual(navigation.findHighlights.ranges.count, query == "needle" ? 1 : 0)
            if query == "elsewhere" {
                // Still at the top, and kept from there: the reader's own move is remembered.
                navigation.persist()
                XCTAssertNotNil(store.position(serverOrigin: "https://example.test", documentID: documentID))
                await navigation.jump(to: .block(navigation.blocks[30].id))
                host.rootView = AnyView(EmptyView())
                await waitUntil(timeout: 5) {
                    store.position(serverOrigin: "https://example.test", documentID: documentID)?.blockID
                        == navigation.blocks[30].id
                }
                XCTAssertEqual(
                    store.position(serverOrigin: "https://example.test", documentID: documentID)?.blockID,
                    navigation.blocks[30].id)
            }
            window.isHidden = true
            await harness.close()
        }
    }

    /// Hosted for real: words the server's newer text brings are found once it lands, and searching
    /// for the open page again starts the bar over at the first match, or takes it away.
    func testSearchFindsTextThatLandsLateAndStartsOverOnThePageAlreadyOpen() async throws {
        let harness = try await makeHarness(long())
        harness.session.setEditing(false)
        await harness.settle()
        let navigation = harness.session.navigation
        navigation.voiceOverEnabled = { false }
        let documentID = UUID()
        func page(_ query: String) -> some View {
            NativeEditorView(
                session: harness.session, title: "List", serverOrigin: "https://example.test",
                documentID: documentID, readingPositions: ReadingPositionStore(userDefaults: defaults),
                showsStandaloneChrome: false, externalIsEditing: false, onRequestEdit: {}
            )
            .environment(\.documentFindIntent, DocumentFindIntent(query: query))
            .environment(LocalizationStore(userDefaults: defaults))
        }
        let host = UIHostingController(rootView: page("needle"))
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
        window.rootViewController = host
        window.isHidden = false
        await waitUntil(timeout: 5) {
            host.view.layoutIfNeeded()
            return !navigation.blocks.isEmpty
        }
        XCTAssertNil(navigation.openedFind)

        let peer = try makeDoc(long(), clientID: 2)
        defer { peer.destroy() }
        let writer = BlockNoteWriter(doc: peer, schemas: BlockNoteWriter.nativePropSchemas)
        try await harness.session.integrateServerState(
            try writer.transaction { _ in try writer.replaceText(block: "p40", range: 0..<0, with: "Needle ") })
        await waitUntil(timeout: 5) {
            host.view.layoutIfNeeded()
            return harness.view.topVisibleBlockID() == "p40"
        }
        XCTAssertEqual(harness.view.topVisibleBlockID(), "p40")
        let first = try XCTUnwrap(navigation.openedFind)

        harness.view.setContentOffset(.zero, animated: false)
        host.rootView = page("needle")
        await waitUntil(timeout: 5) {
            host.view.layoutIfNeeded()
            return harness.view.topVisibleBlockID() == "p40"
        }
        XCTAssertEqual(harness.view.topVisibleBlockID(), "p40")
        XCTAssertNotEqual(navigation.openedFind, first)

        host.rootView = page("nowhere")
        await waitUntil(timeout: 5) {
            host.view.layoutIfNeeded()
            return navigation.openedFind == nil && !navigation.isOutlinePresented
        }
        XCTAssertNil(navigation.openedFind)
        XCTAssertEqual(navigation.findHighlights, .empty)
        window.isHidden = true
        await harness.close()
    }

    /// Hosted for real: a document "Hide completed" was turned on in opens with it on, one it was
    /// not turned on in does not, and entering Editing shows every item without forgetting.
    func testHideCompletedIsOnAgainWhenTheDocumentIsReopened() async throws {
        let remembered = UUID()
        let store = HideCompletedStore(userDefaults: defaults)
        store.setHidden(true, serverOrigin: "https://example.test", documentID: remembered)
        for (documentID, hides) in [(remembered, true), (UUID(), false)] {
            let harness = try await makeHarness([check("done", checked: true), check("open", checked: false)])
            harness.session.setEditing(false)
            await harness.settle()
            func editor(editing: Bool) -> some View {
                NativeEditorView(
                    session: harness.session, title: "List", serverOrigin: "https://example.test",
                    documentID: documentID, readingPositions: ReadingPositionStore(userDefaults: defaults),
                    hideCompletedStore: store, showsStandaloneChrome: false, externalIsEditing: editing,
                    onRequestEdit: {}
                ).environment(LocalizationStore(userDefaults: defaults))
            }
            let host = UIHostingController(rootView: editor(editing: false))
            let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 700))
            window.rootViewController = host
            window.isHidden = false
            await waitUntil(timeout: 5) {
                host.view.layoutIfNeeded()
                return harness.view.window != nil && harness.session.navigation.reading != nil
            }
            XCTAssertEqual(harness.session.surface.isHidden(blockID: "done"), hides)
            XCTAssertFalse(harness.session.surface.isHidden(blockID: "open"))

            host.rootView = editor(editing: true)
            await waitUntil(timeout: 5) {
                host.view.layoutIfNeeded()
                return !harness.session.surface.isHidden(blockID: "done")
            }
            XCTAssertEqual(store.isHidden(serverOrigin: "https://example.test", documentID: documentID), hides)
            window.isHidden = true
            await harness.close()
        }
    }

    /// Back at the top, leaving forgets the position.
    func testLeavingAtTheTopForgetsThePosition() async throws {
        let documentID = UUID()
        let store = ReadingPositionStore(userDefaults: defaults)
        store.save(
            blockID: UUID(), fingerprint: "x", blockIndex: 30, serverOrigin: "https://example.test",
            documentID: documentID)
        let harness = try await makeHarness(long())
        try host(harness.view)
        let navigation = harness.session.navigation
        navigation.enableReadingPosition(store: store, serverOrigin: "https://example.test", documentID: documentID)
        await navigation.refresh()
        navigation.restore()
        navigation.persist()
        XCTAssertNil(store.position(serverOrigin: "https://example.test", documentID: documentID))
        await harness.close()
    }

    // MARK: - VoiceOver over collaborators

    /// Each caret and badge names the peer and what it is; the overlay keeps
    /// them together for VoiceOver instead of between the text's controls.
    func testPeerCaretsAndBadgesHaveVoiceOverLabelsAndAreGrouped() async throws {
        let harness = try await makeHarness([
            paragraph("intro", "Intro paragraph"),
            BlockNoteBlock(
                node: "toggleListItem", props: Self.paragraphProps, runs: [InlineRun("Title")], id: "t",
                children: [paragraph("c1", "Hidden child")]),
        ])
        try host(harness.view)
        let awareness = NativeAwarenessController(replica: try XCTUnwrap(harness.session.replica))
        harness.session.showAwareness(awareness)
        func position(_ block: String, _ offset: Int) async throws -> YRelativePositionJSON {
            try await unwrapped(harness.engine { $0.awarenessPosition(EditorPosition(blockID: block, offset: offset)) })
        }
        func entry(_ id: UInt, _ name: String, _ anchor: YRelativePositionJSON, _ head: YRelativePositionJSON)
            -> AwarenessEntry
        {
            AwarenessEntry(
                clientID: id, clock: 1,
                stateJSON: LocalAwarenessState(
                    name: name, color: "#000000", cursor: AwarenessCursor(anchor: anchor, head: head)
                ).json(wireProtocol: .yWebSocket))
        }
        let caret = try await position("intro", 2)
        let from = try await position("intro", 6)
        let folded = try await position("c1", 2)
        awareness.receive([
            entry(7, "Ada", caret, caret), entry(8, "Bo", from, caret), entry(9, "Cy", folded, folded),
        ])
        await waitUntil { awareness.places.count == 3 }
        harness.view.layoutIfNeeded()
        let overlay = harness.view.cursorOverlay
        let labels = Dictionary(
            uniqueKeysWithValues: overlay.subviews.compactMap { view in
                view.accessibilityIdentifier.map { ($0, view.accessibilityLabel ?? "") }
            })
        XCTAssertEqual(labels["nativeEditor.peerCursor.7"], "Ada, cursor")
        XCTAssertEqual(labels["nativeEditor.peerCursor.8"], "Bo, selection")
        XCTAssertEqual(labels["nativeEditor.peerBadge.9"], "Cy, collaborator in folded content")
        XCTAssertTrue(overlay.shouldGroupAccessibilityChildren)
        XCTAssertFalse(overlay.isAccessibilityElement, "the overlay itself never covers the text")
        await harness.close()
    }

    // MARK: - Review fixes (PR #277)

    private func paragraphText(_ index: Int) -> String {
        "Paragraph \(index) with enough words to wrap onto two lines here."
    }

    private func savePosition(_ store: ReadingPositionStore, at index: Int, documentID: UUID) {
        store.save(
            blockID: UUID(),
            fingerprint: readingPositionFingerprint(of: EditorBlock(kind: .unknown, text: paragraphText(index))),
            blockIndex: index, serverOrigin: "https://example.test", documentID: documentID)
    }

    /// With the sheet closed, typing projects nothing for navigation.
    func testTypingWithTheSheetClosedReprojectsNothing() async throws {
        let harness = try await makeHarness([heading("h1", "Title"), paragraph("p1", "Body")])
        let navigation = harness.session.navigation
        await navigation.refresh()
        setSelection(harness, NSRange(location: try location(harness.session, "p1", 4), length: 0))
        for _ in 0..<5 {
            _ = await harness.run {
                harness.input.typeKey("x")
                return true
            }
        }
        await waitAndConfirmNever(timeout: 1) { navigation.refreshCount > 1 }
        await harness.close()
    }

    /// Leaving records the text shown now, not the outline's older copy.
    func testPersistReadsTheSurfaceNotAStaleOutline() async throws {
        let documentID = UUID()
        let store = ReadingPositionStore(userDefaults: defaults)
        let harness = try await makeHarness(long())
        try host(harness.view)
        let navigation = harness.session.navigation
        navigation.enableReadingPosition(store: store, serverOrigin: "https://example.test", documentID: documentID)
        await navigation.refresh()
        navigation.restore()
        setSelection(harness, NSRange(location: try location(harness.session, "p40", 0), length: 0))
        let typed = await harness.run {
            harness.input.typeKey("Z")
            return true
        }
        XCTAssertTrue(typed)
        let jumped = await navigation.jump(to: .block(try id(navigation, "p40")))
        XCTAssertTrue(jumped)
        navigation.persist()
        let saved = try XCTUnwrap(store.position(serverOrigin: "https://example.test", documentID: documentID))
        XCTAssertEqual(
            saved.fingerprint,
            readingPositionFingerprint(of: EditorBlock(kind: .unknown, text: "Z" + paragraphText(40))))
        await harness.close()
    }

    /// A reader who tapped to type before the restore was decided keeps
    /// their place: no jump, no offer.
    func testRestoreNeverMovesAReaderWhoIsTyping() async throws {
        let documentID = UUID()
        let store = ReadingPositionStore(userDefaults: defaults)
        savePosition(store, at: 40, documentID: documentID)
        let harness = try await makeHarness(long())
        let window = try host(harness.view)
        window.makeKeyAndVisible()
        XCTAssertTrue(harness.view.becomeFirstResponder())
        let navigation = harness.session.navigation
        navigation.enableReadingPosition(store: store, serverOrigin: "https://example.test", documentID: documentID)
        await navigation.refresh()
        navigation.restore()
        await waitAndConfirmNever { harness.view.topVisibleBlockID() != "p0" }
        XCTAssertEqual(navigation.reading?.offersBackToTop, false)
        await harness.close()
    }

    /// A restore decided before the view had a size is dropped when the
    /// reader starts typing before it can scroll.
    func testAPendingRestoreIsDroppedOnceTheReaderTypes() async throws {
        let documentID = UUID()
        let store = ReadingPositionStore(userDefaults: defaults)
        savePosition(store, at: 40, documentID: documentID)
        let harness = try await makeHarness(long())
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 500))
        window.addSubview(harness.view)
        window.makeKeyAndVisible()
        harness.view.frame = CGRect(x: 0, y: 0, width: 390, height: 0)
        let navigation = harness.session.navigation
        navigation.enableReadingPosition(store: store, serverOrigin: "https://example.test", documentID: documentID)
        await navigation.refresh()
        navigation.restore()
        XCTAssertTrue(navigation.reading?.hasPendingRestoreScroll == true, "decided, waiting for a size")
        XCTAssertTrue(harness.view.becomeFirstResponder())
        harness.view.frame = window.bounds
        harness.view.layoutIfNeeded()
        await waitAndConfirmNever { harness.view.topVisibleBlockID() != "p0" }
        XCTAssertEqual(navigation.reading?.offersBackToTop, false)
        await harness.close()
    }

    // MARK: - Caret reveal under the shell's header and footer

    /// A short page as the shell lays it out: the header in `contentInset.top`,
    /// the subpages footer in `contentInset.bottom`, the keyboard already
    /// taken out of the bounds. The numbers are a measured iPhone run.
    private func shortShellPage() -> NativeTextView {
        let view = NativeTextView()
        view.frame = CGRect(x: 0, y: 0, width: 402, height: 327)
        view.contentInset = UIEdgeInsets(top: 114, left: 0, bottom: 135, right: 0)
        view.contentSize = CGSize(width: 402, height: 101)
        view.contentOffset.y = -114
        return view
    }

    /// The header and footer scroll with the text, so a caret on screen
    /// between them is visible: UIKit's reveal must not move the page (it
    /// scrolled to fit the selection rect above the footer on every keystroke).
    func testCaretRevealOnAShortPageLeavesTheHeaderAndFooterInPlace() {
        let view = shortShellPage()
        view.scrollRectToVisible(CGRect(x: 16, y: 15, width: 2, height: 22), animated: false)
        XCTAssertEqual(view.contentOffset.y, -114, accuracy: 0.5, "the caret under the header is on screen")
        view.scrollRectToVisible(CGRect(x: 16, y: 16, width: 370, height: 84.6), animated: false)
        XCTAssertEqual(view.contentOffset.y, -114, accuracy: 0.5, "the selection rect above the footer is on screen")
    }

    /// Below the bounds (or above them) the reveal still scrolls, just far
    /// enough to show the rect at the edge, never by the header or footer.
    func testCaretRevealScrollsOnlyAsFarAsTheBoundsEdge() {
        let view = shortShellPage()
        view.contentSize = CGSize(width: 402, height: 2_000)
        view.scrollRectToVisible(CGRect(x: 16, y: 600, width: 2, height: 22), animated: false)
        XCTAssertEqual(
            view.contentOffset.y, 622 + DocsSpacing.spaceBase - 327, accuracy: 0.5,
            "the caret lands at the bottom edge, clear of the format bar")
        view.scrollRectToVisible(CGRect(x: 16, y: 100, width: 2, height: 22), animated: false)
        XCTAssertEqual(
            view.contentOffset.y, 100 - DocsSpacing.spaceBase, accuracy: 0.5, "the caret lands at the top edge")
    }

    /// Typing at the end of a paragraph taller than the visible text: UIKit reveals the caret,
    /// then the paragraph's rect; the second must not pull the caret back off screen.
    func testRevealingAParagraphTallerThanTheViewKeepsTheCaretShown() {
        let view = shortShellPage()
        view.contentSize = CGSize(width: 402, height: 2_000)
        view.scrollRectToVisible(CGRect(x: 16, y: 878, width: 2, height: 22), animated: false)
        let caretShown = view.contentOffset.y
        XCTAssertEqual(caretShown, 900 + DocsSpacing.spaceBase - 327, accuracy: 0.5)
        view.scrollRectToVisible(CGRect(x: 0, y: 400, width: 402, height: 500), animated: false)
        XCTAssertEqual(view.contentOffset.y, caretShown, accuracy: 0.5, "the paragraph already fills the view")
    }

    /// The page header is `contentInset.top` and scrolls away: only the bars above the text cover a
    /// heading a jump lands on.
    func testAJumpPutsTheHeadingAtTheTopUnderAPageHeader() async throws {
        let harness = try await makeHarness(long())
        let window = try host(harness.view)
        defer { window.isHidden = true }
        harness.view.contentInset.top = 114
        let barInset = harness.view.adjustedContentInset.top - 114

        XCTAssertTrue(harness.view.scroll(toBlock: "h45", surface: harness.session.surface))

        let layout = try XCTUnwrap(harness.view.textLayoutManager)
        let content = try XCTUnwrap(layout.textContentManager)
        let entry = try XCTUnwrap(harness.session.surface.rangeIndex.entry(for: "h45"))
        let location = try XCTUnwrap(
            content.location(content.documentRange.location, offsetBy: entry.range.location))
        let frame = try XCTUnwrap(layout.textLayoutFragment(for: location)).layoutFragmentFrame
        XCTAssertEqual(
            frame.minY + harness.view.textContainerInset.top - harness.view.contentOffset.y, barInset, accuracy: 1)
        XCTAssertEqual(harness.view.topVisibleBlockID(), "h45")
        await harness.close()
    }

    /// Hiding rows holds the reader's block still, but with the title in view the page stays put: the
    /// control that hides them is in the header.
    func testRowsThatHideHoldNoBlockWhileTheHeaderIsInView() async throws {
        let harness = try await makeHarness(long())
        let window = try host(harness.view)
        defer { window.isHidden = true }
        harness.view.contentInset.top = 114
        harness.view.contentOffset.y = -harness.view.adjustedContentInset.top
        harness.view.layoutIfNeeded()
        XCTAssertEqual(harness.view.topVisibleBlockID(), "p0")
        XCTAssertNil(harness.view.readingBlockID())

        XCTAssertTrue(harness.view.scroll(toBlock: "h45", surface: harness.session.surface))
        XCTAssertEqual(harness.view.readingBlockID(), "h45")
        await harness.close()
    }

    /// The format bar, a picker or a notice takes room at the bottom of the page: the caret's line
    /// must not end up behind it.
    func testACaretStaysOnScreenWhenABarTakesRoomAtTheBottom() async throws {
        let harness = try await makeHarness(long())
        let controller = NativeCanvasViewController(textView: harness.view)
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        harness.view.isEditable = true
        harness.view.becomeFirstResponder()
        let entry = try XCTUnwrap(harness.session.surface.rangeIndex.entry(for: "p20"))
        harness.view.selectedRange = NSRange(location: entry.range.location, length: 0)
        harness.view.restore(.caret, surface: harness.session.surface)
        let end = try XCTUnwrap(harness.view.selectedTextRange?.end)
        // The caret's line right at the bottom edge.
        harness.view.contentOffset.y = harness.view.caretRect(for: end).maxY - harness.view.bounds.height + 4

        controller.view.frame.size.height -= 80
        controller.view.layoutIfNeeded()

        XCTAssertLessThanOrEqual(harness.view.caretRect(for: end).maxY, harness.view.bounds.maxY)

        // A caret the reader scrolled away from is left where it is.
        harness.view.contentOffset.y = 0
        controller.view.frame.size.height -= 80
        controller.view.layoutIfNeeded()
        XCTAssertEqual(harness.view.contentOffset.y, 0, accuracy: 1)
        await harness.close()
    }

    // MARK: - The reading place across a reflow

    /// A rotation or a resize re-wraps every line: the same offset then points at different
    /// words, so the block at the top of the screen is put back there.
    func testANewWidthKeepsTheReadersBlockAtTheTop() async throws {
        let harness = try await makeHarness(long())
        let window = try host(harness.view)
        defer { window.isHidden = true }
        XCTAssertTrue(harness.view.scroll(toBlock: "h45", surface: harness.session.surface))
        XCTAssertEqual(harness.view.topVisibleBlockID(), "h45")

        let place = try XCTUnwrap(harness.view.readingPlace())
        window.frame = CGRect(x: 0, y: 0, width: 820, height: 500)
        harness.view.frame = window.bounds
        harness.view.layoutIfNeeded()
        harness.view.restore(place, surface: harness.session.surface)

        XCTAssertEqual(harness.view.topVisibleBlockID(), "h45", "the reader keeps their block across a resize")
        await harness.close()
    }

    /// A text-size change rebuilds every line's height for the same reason.
    func testATextSizeChangeKeepsTheReadersBlockAtTheTop() async throws {
        let harness = try await makeHarness(long())
        let window = try host(harness.view)
        defer { window.isHidden = true }
        XCTAssertTrue(harness.view.scroll(toBlock: "h45", surface: harness.session.surface))
        XCTAssertEqual(harness.view.topVisibleBlockID(), "h45")

        let place = try XCTUnwrap(harness.view.readingPlace())
        harness.session.surface.updatePresentation(
            traits: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge),
            labels: harness.session.surface.labels)
        harness.view.layoutIfNeeded()
        harness.view.restore(place, surface: harness.session.surface)

        XCTAssertEqual(harness.view.topVisibleBlockID(), "h45", "the reader keeps their block across a text size")
        await harness.close()
    }

    /// UIKit drops the text's layout for Bold Text before the view is updated: by then the offset reads
    /// as other words, so the place is taken when the trait changes, once.
    func testBoldTextTakesTheReadingPlaceBeforeTheLayoutIsDropped() async throws {
        let harness = try await makeHarness(long())
        let controller = NativeCanvasViewController(textView: harness.view)
        let window = try makeTestWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 600))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.layoutIfNeeded()
        XCTAssertTrue(harness.view.scroll(toBlock: "h45", surface: harness.session.surface))
        let place = try XCTUnwrap(harness.view.readingPlace())
        XCTAssertNil(controller.takePlaceBeforeTraits())

        controller.traitOverrides.legibilityWeight = .bold
        controller.updateTraitsIfNeeded()

        XCTAssertEqual(controller.takePlaceBeforeTraits(), place)
        XCTAssertNil(controller.takePlaceBeforeTraits())
        await harness.close()
    }

    /// While typing there is no reading place to keep — the caret is what must stay on screen,
    /// whatever the new text size did to the lines around it.
    func testATextSizeChangeWhileTypingKeepsTheCaretShown() async throws {
        let harness = try await makeHarness(long())
        let window = try host(harness.view)
        defer { window.isHidden = true }
        harness.session.setEditing(true)
        XCTAssertTrue(harness.view.becomeFirstResponder())
        let caret = try location(harness.session, "p30", 4)
        setSelection(harness, NSRange(location: caret, length: 0))
        harness.view.layoutIfNeeded()

        let place = try XCTUnwrap(harness.view.readingPlace())
        harness.session.surface.updatePresentation(
            traits: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge),
            labels: harness.session.surface.labels)
        harness.view.layoutIfNeeded()
        harness.view.restore(place, surface: harness.session.surface)

        let caretPosition = try XCTUnwrap(
            harness.view.position(from: harness.view.beginningOfDocument, offset: caret))
        let caretRect = harness.view.caretRect(for: caretPosition)
        XCTAssertTrue(harness.view.bounds.contains(caretRect), "the caret is on screen after the text grew")
        await harness.close()
    }

    /// Halfway through a long paragraph stays halfway through it, and the top of the page is left alone.
    func testTheReadingPlaceKeepsHowFarIntoABlockTheReaderIs() async throws {
        let text = String(repeating: "Words that wrap over many lines. ", count: 120)
        let blocks = ["a", "b", "c"].map {
            BlockNoteBlock(
                node: "paragraph", props: Self.paragraphProps, runs: [InlineRun(text)], id: $0)
        }
        let harness = try await makeHarness(blocks)
        let window = try host(harness.view)
        defer { window.isHidden = true }
        harness.view.contentInset.top = 200
        harness.view.contentOffset.y = -200
        XCTAssertNil(harness.view.readingPlace(), "the header is in view")

        XCTAssertTrue(harness.view.scroll(toBlock: "b", surface: harness.session.surface))
        harness.view.contentOffset.y += 700
        harness.view.layoutIfNeeded()
        guard case .block("b", let before)? = harness.view.readingPlace() else { return XCTFail("in the paragraph") }
        XCTAssertGreaterThan(before, 0.1)

        window.frame = CGRect(x: 0, y: 0, width: 820, height: 500)
        harness.view.frame = window.bounds
        harness.view.restore(.block("b", fraction: before), surface: harness.session.surface)
        guard case .block("b", let after)? = harness.view.readingPlace() else { return XCTFail("still in it") }
        XCTAssertEqual(after, before, accuracy: 0.02)
        await harness.close()
    }

    /// Stepping to a match late in a long paragraph scrolls to the match's own line (keeping
    /// `visibleTopInset` under a page header), not the top of the paragraph.
    func testSteppingScrollsToAMatchLateInALongParagraph() async throws {
        let filler = String(repeating: "Words that wrap over many lines. ", count: 120)
        let trailing = String(repeating: "Trailing words that wrap over lines. ", count: 40)
        let longText = filler + "uniqueneedle " + trailing
        let harness = try await makeHarness([paragraph("p", longText)])
        let window = try host(harness.view)
        defer { window.isHidden = true }
        harness.view.contentInset.top = 114
        harness.view.contentOffset.y = -harness.view.adjustedContentInset.top
        harness.view.layoutIfNeeded()
        let barInset = harness.view.adjustedContentInset.top - 114

        let navigation = harness.session.navigation
        await navigation.refresh()
        let match = try XCTUnwrap(findMatches(in: navigation.blocks, query: "uniqueneedle").first)
        let entry = try XCTUnwrap(harness.session.surface.rangeIndex.entry(for: "p"))
        let matchOffset = entry.range.location + match.range.lowerBound
        let matchPosition = try XCTUnwrap(
            harness.view.position(from: harness.view.beginningOfDocument, offset: matchOffset))
        XCTAssertGreaterThan(
            harness.view.caretRect(for: matchPosition).minY, harness.view.bounds.maxY,
            "the late match starts below the initial viewport")

        let jumped = await navigation.jump(to: .match(match))
        XCTAssertTrue(jumped)
        harness.view.layoutIfNeeded()

        let landed = harness.view.caretRect(for: matchPosition)
        XCTAssertGreaterThan(harness.view.contentOffset.y, 0, "scrolled down into the paragraph")
        XCTAssertGreaterThanOrEqual(
            landed.minY, harness.view.bounds.minY + barInset - 2, "the match sits clear of the top bar")
        XCTAssertLessThanOrEqual(landed.maxY, harness.view.bounds.maxY + 2, "the match is inside the viewport")
        // Default offset 0 still returns to the top of the block.
        XCTAssertTrue(harness.view.scroll(toBlock: "p", surface: harness.session.surface))
        XCTAssertLessThan(harness.view.contentOffset.y, landed.minY - 100)
        await harness.close()
    }
}
