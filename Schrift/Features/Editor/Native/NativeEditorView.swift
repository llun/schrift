import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct NativeEditorView: View {
    let session: NativeEditorSession
    let title: String
    /// The document's server origin: image previews load only through a
    /// loader of this server's session (`MarkdownImageView.matchesSession`).
    /// Required, like the reading surface's image sites.
    let serverOrigin: String
    /// The save status, shown only while typing is enabled.
    var saveStatus: SaveStatusDisplay? = nil
    var saveFailureDetail: String? = nil
    var saveFailureOffersRetry = true
    var onSave: () -> Void = {}
    /// Offline, image previews show cached bytes and issue no request.
    var isOffline = false
    /// Where this document is remembered as read (PR10b); nil keeps no position.
    var documentID: UUID? = nil
    /// A host's own store (tests); the app's by default.
    var readingPositions: ReadingPositionStore? = nil
    /// Where "Hide completed" is remembered, per document on this device.
    /// A host's own store (tests); the app's by default.
    var hideCompletedStore: HideCompletedStore? = nil
    /// Uploads a media block's file (PR13a): the server's id for the document
    /// (nil for one only this device knows, which cannot upload) and the
    /// coordinator's durable queue (PR13b); no queue offers no upload.
    var uploadDocumentID: UUID? = nil
    var mediaQueue: DocumentSaveCoordinator? = nil
    /// Cached title resolver for linked document chips (read-only display).
    var documentTitle: (@MainActor (UUID) -> String?)? = nil
    /// Version token for `documentTitle`'s underlying caches; when unchanged across keystrokes,
    /// page-link titles are not re-walked.
    var documentTitleVersion: EditorViewModel.DocumentTitleVersion? = nil
    /// Resolves a linked document by ID before pushing onto navigation (PR13c1).
    var resolveLinkedDocument: (@MainActor (UUID) async -> Document?)? = nil
    /// Opens a resolved linked document onto the caller's navigation stack (PR13c1).
    var onOpenDocument: ((Document) -> Void)? = nil
    /// Shared page-link and `@` mention candidate source (PR13c2).
    var inlinePickerSource: NativeInlinePickerSource? = nil
    /// Whether this view owns the navigation title and standalone toolbar (`--native-typing` / unit tests).
    /// When false, `EditorView` owns the unified document chrome.
    var showsStandaloneChrome = true
    /// Optional header (`EditorDocumentHeader`) hosted in the text view's top content inset.
    var headerContent: (() -> AnyView)? = nil
    /// Optional footer (`subpagesSection`) hosted in the text view's bottom content inset.
    var footerContent: (() -> AnyView)? = nil
    /// Optional shell-owned outline state when hosted inside `EditorView`.
    var externalOutlinePresented: Binding<Bool>? = nil
    var externalOutlineFocusesFind: Binding<Bool>? = nil
    /// Shell-owned so Options, which holds the switch, can turn it on; the page only offers it off.
    var externalHidesCompleted: Binding<Bool>? = nil
    var outlineShortcutEnabled = true
    var outlineClosesOutline = false
    var onOutlineAppear: (() -> Void)? = nil
    var onOutlineDismiss: (() -> Void)? = nil
    var onScrollInteraction: (() -> Void)? = nil
    /// Shell-owned Reading ↔ Editing mode handoff (G04). When nil, defaults to `session.input != nil`.
    var externalIsEditing: Bool? = nil
    /// False while the title field holds focus: the format bar then acts on nothing, rather than
    /// on the body's selection, which the person is no longer editing.
    var formatsBody = true
    var onRequestEdit: (() -> Void)? = nil
    var onExitEditing: (() -> Void)? = nil
    @Environment(LocalizationStore.self) private var loc
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPresentingOutline = false
    /// Looks for what a page opened from search was searched for, while the server's text may still land.
    @State private var findTask: Task<Void, Never>?
    /// No restore was offered, so where the reader got to is only kept once they have moved.
    @State private var openedFromSearch = false
    @Environment(\.documentFindIntent) private var findIntent
    @State private var outlineFocusesFind = false
    /// The app's image loader; a host without one shows image placeholders.
    @Environment(ImageLoader.self) private var images: ImageLoader?
    /// The app's video poster loader; a host without one shows clean video cards.
    @Environment(VideoPosterLoader.self) private var posters: VideoPosterLoader?
    @Environment(AttachmentLoader.self) private var attachments: AttachmentLoader?
    @Environment(\.docsTheme) private var theme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.legibilityWeight) private var legibilityWeight
    @State private var linkTarget: NativeLinkTarget?
    /// The table whose editor is open (PR11a).
    @State private var openTable: NativeTableRequest?
    /// Page links tapped in the open table that could not be opened.
    @State private var failedTableLinks = 0
    @State private var lastTable: String?
    /// The column group whose editor is open (PR12a).
    @State private var openColumns: ColumnEditorModel?
    @State private var lastColumns: String?
    /// A find or outline result in a column, opened once the outline has gone (PR12c).
    @State private var pendingColumnJump: ColumnJump?
    /// Where the Mac's slash menu opens: the caret's rect in the text canvas, captured when the
    /// menu appears (B14). Nil anchors it to the bottom inset instead.
    @State private var slashMenuAnchor: CGRect?
    /// The media block whose inspector is open, and the document's uploads (PR13a).
    @State private var openMedia: NativeMediaRequest?
    /// The focused source block or inline `<math>` editor currently open (PR14).
    @State private var openSource: NativeSourceRequest?
    @State private var lastSource: NativeSourceRequest?
    @State private var uploads: NativeMediaUploads?
    @State private var linkCoordinator = NativeDocumentLinkCoordinator()
    @State private var hidesCompletedChecklists = false
    @State private var checklistSettling = ChecklistSettlingStore<String>()
    @State private var checklistSettleTasks: [String: Task<Void, Never>] = [:]
    @State private var revealFocusRequest = false

    private var canEditDocument: Bool {
        session.input != nil && session.isWritable
    }

    private var isEditing: Bool {
        externalIsEditing ?? (session.input != nil)
    }

    /// The empty card is for pages the user cannot edit; a writable empty page
    /// mounts the canvas so its first line can take the hint and a tap.
    var showsEmptyState: Bool {
        session.hasUnsupportedRoot || (session.surface.blocks.isEmpty && !canEditDocument)
    }

    private var shouldShowReadingChecklistControls: Bool {
        !isEditing && !session.hasUnsupportedRoot && session.surface.checklistSummary.hiddenCompleted > 0
    }

    private var hidesCompleted: Binding<Bool> {
        externalHidesCompleted ?? $hidesCompletedChecklists
    }

    private var effectiveHeaderContent: (() -> AnyView)? {
        guard headerContent != nil || shouldShowReadingChecklistControls else { return nil }
        let baseHeader = headerContent
        let showControls = shouldShowReadingChecklistControls
        let hiddenCount = session.surface.checklistSummary.hiddenCompleted
        return {
            AnyView(
                VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
                    if let baseHeader {
                        baseHeader()
                    }
                    if showControls {
                        ChecklistReadingControls(
                            hiddenCount: hiddenCount,
                            revealFocusRequest: $revealFocusRequest,
                            onShow: { hidesCompleted.wrappedValue = false }
                        )
                        .padding(.horizontal, EditorBlockMetrics.gutter)
                    }
                }
            )
        }
    }

    private var outlinePresentedBinding: Binding<Bool> {
        externalOutlinePresented ?? $isPresentingOutline
    }

    private var outlineFocusesFindBinding: Binding<Bool> {
        externalOutlineFocusesFind ?? $outlineFocusesFind
    }

    private var isOutlinePresented: Bool {
        outlinePresentedBinding.wrappedValue
    }

    /// The Format menu's marks apply to the page's text while it is being edited and nothing of its
    /// own — or of an open column editor's — covers that text.
    private var canFormatDocument: Bool {
        guard isEditing, formatsBody, openSource == nil, openMedia == nil, linkTarget == nil, !isOutlinePresented
        else { return false }
        guard let openColumns else { return true }
        return openColumns.linkTarget == nil && openColumns.openMedia == nil && openColumns.openSource == nil
    }

    /// The Format menu's marks and Link, which a code block does not take.
    private var canMarkDocument: Bool {
        // A table's cells hold no code.
        guard canFormatDocument, openTable == nil, openColumns?.openTable == nil else { return canFormatDocument }
        return (openColumns.map { $0.activeSession?.input } ?? session.input)?.takesMarks != false
    }

    /// The caret block's type for the Format menu, from whichever text the menu would reach: the
    /// page's, or an open column editor's. A table's cells take marks but no style.
    private var documentCaretStyle: NativeInputCoordinator.CaretStyle? {
        guard canFormatDocument, openTable == nil, openColumns?.openTable == nil else { return nil }
        let input = openColumns.map { $0.activeSession?.input } ?? session.input
        return input?.canApplyStyle == true ? input?.caretStyle : nil
    }

    /// Apart from `body`: one chain is more than the type checker takes.
    private var canvasWithBars: some View {
        let _ = session.presentationRevision
        return Group {
            if showsEmptyState {
                if headerContent != nil || footerContent != nil {
                    ScrollView {
                        VStack(alignment: .leading, spacing: EditorBlockMetrics.blockSpacing) {
                            if let headerContent {
                                headerContent()
                            }
                            Group {
                                if session.hasUnsupportedRoot {
                                    ContentUnavailableView {
                                        Label {
                                            Text(loc[.native_editor_preserved_title])
                                        } icon: {
                                            MaterialSymbol(.description, size: 52)
                                        }
                                    } description: {
                                        Text(loc[.native_editor_preserved_body])
                                    }
                                } else {
                                    emptyDocumentView
                                }
                            }
                            // It hugs its text in a scroll view, which the leading stack would pin left.
                            .frame(maxWidth: .infinity)
                            if let footerContent {
                                footerContent()
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .readingColumn()
                    }
                    .scrollDismissesKeyboard(.interactively)
                } else if session.hasUnsupportedRoot {
                    ContentUnavailableView {
                        Label {
                            Text(loc[.native_editor_preserved_title])
                        } icon: {
                            MaterialSymbol(.description, size: 52)
                        }
                    } description: {
                        Text(loc[.native_editor_preserved_body])
                    }
                } else {
                    emptyDocumentView
                }
            } else if !isEditing && session.surface.checklistSummary.allBlocksHidden {
                ScrollView {
                    VStack(alignment: .leading, spacing: EditorBlockMetrics.blockSpacing) {
                        if let effectiveHeader = effectiveHeaderContent {
                            effectiveHeader()
                        }
                        if let footerContent {
                            footerContent()
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .readingColumn()
                }
                .scrollDismissesKeyboard(.interactively)
            } else {
                NativeTextCanvas(
                    session: session, contentSize: uiContentSizeCategory(for: dynamicTypeSize),
                    legibilityWeight: uiLegibilityWeight(for: legibilityWeight),
                    labels: .document(loc),
                    theme: theme, loc: loc, images: images, posters: posters, attachments: attachments,
                    serverOrigin: serverOrigin, isOffline: isOffline,
                    uploads: uploads,
                    onOpenTable: {
                        requestEditIfWritable()
                        openTable = NativeTableRequest(id: $0)
                    },
                    onOpenColumns: {
                        requestEditIfWritable()
                        openColumns = columnEditor($0)
                    },
                    onOpenMedia: {
                        requestEditIfWritable()
                        openMedia = NativeMediaRequest(id: $0)
                    },
                    onOpenSource: {
                        requestEditIfWritable()
                        openSource = $0
                    },
                    uploadingBlocks: uploads?.uploadingBlocks ?? [], waitingUploads: uploads?.waitingBlocks ?? [],
                    failedUploads: uploads?.failedBlocks ?? [],
                    documentTitle: documentTitle,
                    documentTitleVersion: documentTitleVersion,
                    onOpenDocument: { id, _ in openInlineDocument(id) },
                    inlinePickerSource: inlinePickerSource,
                    headerContent: effectiveHeaderContent,
                    footerContent: footerContent,
                    onScrollInteraction: onScrollInteraction,
                    onRequestEdit: {
                        // An empty page's first line is the tap target: enter editing and focus the body.
                        if session.surface.blocks.isEmpty {
                            handleEmptyBodyTap()
                        } else {
                            requestEditIfWritable()
                        }
                    },
                    onToggleCheckbox: { blockID in
                        handleCheckboxToggle(blockID: blockID)
                    }
                )
                .overlay(alignment: .topLeading) {
                    // The Mac's slash menu, at the caret it was typed at (B14). Its overlay shares
                    // the canvas's frame, and `slashMenuCaretRect` answers in that same visible
                    // space, so the caret rect needs no conversion here.
                    if DocsPlatform.isMac, isEditing, let input = session.input,
                        let slash = input.slashMenu, let caret = slashMenuAnchor
                    {
                        SlashMenuAtCaret(input: input, slash: slash) { _ in caret }
                    }
                }
                .id(ObjectIdentifier(session))
            }
        }
        // Over the text, above the formatting bar's inset.
        .overlay(alignment: .bottom) { backToTopOffer }
        .accessibilityActions {
            if session.navigation.reading?.offersBackToTop == true {
                Button(loc[.editor_back_to_top]) { session.navigation.backToTop() }
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                if let find = session.navigation.openedFind {
                    DocumentFindBar(
                        query: find.query, blocks: session.navigation.blocks,
                        cardBlockIDs: session.navigation.cardBlockIDs,
                        // VoiceOver goes to the match the page opens at, then stays on the bar's
                        // buttons, which say which match it is.
                        onScroll: { jump($0, deliberate: $1, movesVoiceOver: !$1) },
                        onHighlight: { session.navigation.showFindHighlights($0) },
                        onClose: closeFind
                    )
                    .id(find.id)
                }
                if let input = session.input, let recovery = input.composition.pendingRecoveries.first {
                    recoveryBanner(recovery, input: input)
                }
                if openMedia == nil, let failure = uploads?.failure {
                    NativeEditorNotice(text: failure.text(loc))
                        .accessibilityIdentifier("nativeEditor.mediaNotice")
                }
                if let key = session.input?.noticeKey {
                    NativeEditorNotice(text: loc[key])
                        .accessibilityIdentifier("nativeEditor.inputNotice")
                }
                if let input = session.input, isEditing {
                    GlassEffectContainer(spacing: DocsSpacing.space2xs) {
                        VStack(spacing: 0) {
                            // The slash menu, offering only what this editor can apply;
                            // each choice is one durable type change.
                            if let slash = input.slashMenu {
                                // On the Mac it opens at the caret instead (B14); with no caret to
                                // anchor to, it stays here, docked above the keyboard's place.
                                if !DocsPlatform.isMac || slashMenuAnchor == nil {
                                    SlashMenuView(
                                        query: slash.query, available: input.slashItems,
                                        highlightedIndex: slash.highlightedIndex
                                    ) { item in
                                        input.applySlashItem(item)
                                    }
                                    .padding(.horizontal, DocsSpacing.gutter)
                                    .padding(.bottom, slash.matches.isEmpty ? 0 : DocsSpacing.space2xs)
                                }
                            } else {
                                NativeInlinePickerHost(input: input)
                            }
                            // The Mac's sits under the title bar instead (the top inset below).
                            if !DocsPlatform.isMac {
                                NativeFormattingBar(input: input, actsOnBody: formatsBody) { linkTarget = $0 }
                            }
                        }
                    }
                }
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if DocsPlatform.isMac, let input = session.input, isEditing {
                NativeFormattingBar(input: input, actsOnBody: formatsBody) { linkTarget = $0 }
            }
        }
    }

    var body: some View {
        canvasWithBars
            .fullScreenCover(
                item: $openTable,
                onDismiss: { [session] in
                    // Back to the document, after the table (the keyboard stays up).
                    if let id = lastTable { session.input?.focus(after: id) }
                    flushPendingLinkedDocument()
                }
            ) { request in
                TableEditorScreen(
                    document: session, tableID: request.id, labels: .document(loc),
                    doneTitle: loc[.editor_action_done],
                    cellLabel: { String(format: loc[.native_editor_table_cell], $0, $1) }, text: { loc[$0] },
                    documentTitle: documentTitle,
                    serverOrigin: serverOrigin,
                    isOffline: isOffline,
                    inlinePickerSource: inlinePickerSource, failedLinks: failedTableLinks,
                    onOpenDocument: { id, _ in openInlineDocument(id) },
                    onClose: {
                        lastTable = request.id
                        openTable = nil
                    }
                )
                .ignoresSafeArea()
                .environment(loc)
            }
            .fullScreenCover(
                item: $openColumns,
                onDismiss: { [session] in
                    // Back to the document, after the group (the keyboard stays up).
                    if let id = lastColumns { session.input?.focus(after: id) }
                    flushPendingLinkedDocument()
                }
            ) { model in
                ColumnEditorScreen(
                    model: model, serverOrigin: serverOrigin, isOffline: isOffline, uploads: uploads,
                    documentTitle: documentTitle, inlinePickerSource: inlinePickerSource,
                    onOpenDocument: { id, _ in openInlineDocument(id) }
                )
                .environment(loc)
            }
            .sheet(
                item: $openMedia,
                onDismiss: { flushPendingLinkedDocument() }
            ) { request in
                NativeMediaInspector(
                    session: session, blockID: request.id, uploads: uploads, serverOrigin: serverOrigin,
                    isOffline: isOffline, onClose: { openMedia = nil }
                )
                .environment(loc)
            }
            .sheet(
                item: $openSource,
                onDismiss: { [session] in
                    if linkCoordinator.pendingDocument == nil, let request = lastSource {
                        session.input?.focus(after: request)
                    }
                    lastSource = nil
                    flushPendingLinkedDocument()
                }
            ) { request in
                NativeSourceEditorScreen(
                    document: session, request: request, labels: .document(loc),
                    doneTitle: loc[.editor_action_done], goneTitle: loc[.native_editor_source_gone],
                    contentSize: uiContentSizeCategory(for: dynamicTypeSize), text: { loc[$0] },
                    onClose: {
                        lastSource = request
                        openSource = nil
                    }
                )
                .environment(loc)
            }
            .onChange(of: session.input?.requestedMedia) { _, id in
                // The slash menu's new media block: its inspector uploads or links the file.
                guard let id else { return }
                session.input?.requestedMedia = nil
                openMedia = NativeMediaRequest(id: id)
            }
            .onChange(of: session.input?.slashMenuQuery) { _, query in
                // The Mac's slash menu opens at the caret it was typed at (B14), and a scroll while it
                // is up moves that caret (`NativeInputCoordinator.textViewDidLayout`).
                slashMenuAnchor = query == nil ? nil : session.input?.slashMenuCaretRect
            }
            .onChange(of: session.input?.requestedSource) { _, request in
                // The slash menu's new `mathBlock` or inline `<math>` chip opens immediately.
                guard let request else { return }
                session.input?.requestedSource = nil
                openSource = request
            }
            .task(id: ObjectIdentifier(session)) {
                // One uploads object per session: a reopened session (another
                // account) never inherits the previous one's.
                uploads = nil
                guard let mediaQueue else { return }
                uploads = session.makeMediaUploads(uploadsToServer: uploadDocumentID != nil, queue: mediaQueue)
            }
            .nativeLinkEditing(
                $linkTarget, input: isEditing && linkCoordinator.pendingDocument == nil ? session.input : nil, loc: loc,
                onDismiss: { flushPendingLinkedDocument() }
            )
            .onChange(of: ObjectIdentifier(session), initial: true) { _, _ in
                cancelAllSettleTasks()
                checklistSettling.removeAll()
                session.input?.onRequestLinkEdit = { linkTarget = $0 }
                session.input?.onDone = { onExitEditing?() }
                session.input?.onRefusedComposition = { onExitEditing?() }
                session.input?.onSlashMenuCaretChange = { slashMenuAnchor = $0 }
                session.input?.slashTitle = { loc[$0] }
                // On the Mac, Escape also finishes editing once no picker, table or column claims it.
                if DocsPlatform.isMac { session.input?.onExit = { onExitEditing?() } }
                // Before the first frame, so completed items never flash, and before the reading
                // position is restored, which goes only to a block on the page.
                hidesCompleted.wrappedValue =
                    documentID.map {
                        (hideCompletedStore ?? HideCompletedStore()).isHidden(
                            serverOrigin: serverOrigin, documentID: $0)
                    } ?? false
                syncEditingAndChecklistPresentation(editing: isEditing, scrollSurvivor: false)
            }
            // A source editor, a media inspector, the link sheet and the outline cover the page's
            // text, as does one of an open column editor's own: the marks would reach a selection
            // nobody is looking at. A table's text view and a column's do take them (B14).
            .focusedSceneValue(\.canFormatDocument, canFormatDocument)
            .focusedSceneValue(\.canMarkDocument, canMarkDocument)
            // The Mac's Format menu marks the caret block's own type, where the bar's "Aa" menu can.
            .focusedSceneValue(\.documentCaretStyle, documentCaretStyle)
            .focusedSceneValue(\.editorCoversDocument, hasPresentedNavigationCover())
            .onChange(of: hidesCompleted.wrappedValue) { _, hides in hidesCompletedDidChange(hides) }
            .onChange(of: findIntent) { _, _ in _ = openFind() }
            .onChange(of: isEditing, initial: false) { _, editing in
                if editing, findTask != nil || session.navigation.openedFind != nil { closeFind() }
                revealFocusRequest = false
                syncEditingAndChecklistPresentation(editing: editing, scrollSurvivor: true)
            }
            .modifier(
                DocumentOutlinePresentation(
                    isPresented: outlinePresentedBinding, focusesFind: outlineFocusesFindBinding.wrappedValue,
                    documentTitle: title,
                    blocks: session.navigation.blocks, cardBlockIDs: session.navigation.cardBlockIDs,
                    findShortcutTitle: loc[.outline_find_placeholder],
                    // Off while a table, column, media, source or link editor covers the document, as
                    // design-system.md asks; the Mac's Find menu item would otherwise open the outline over it.
                    findShortcutEnabled: !session.hasUnsupportedRoot && outlineShortcutEnabled && openTable == nil
                        && openColumns == nil && openMedia == nil && openSource == nil && linkTarget == nil,
                    closesOutline: outlineClosesOutline,
                    onFindShortcut: { presentOutline(focusingFind: true) },
                    // A find step keeps VoiceOver on the sheet's buttons, which say which match it is.
                    onScroll: { target in jump(target, movesVoiceOver: target == .header) },
                    onAppear: {
                        session.navigation.isOutlinePresented = true
                        onOutlineAppear?()
                    },
                    onDismiss: {
                        session.navigation.isOutlinePresented = false
                        onOutlineDismiss?()
                        if let jump = pendingColumnJump {
                            pendingColumnJump = nil
                            openColumns = columnEditor(jump.group, target: (jump.column, jump.block))
                        } else {
                            flushPendingLinkedDocument()
                        }
                    },
                    onSelectHeading: { jump(.block($0)) },
                    onQueryMatch: { target in jump(target, deliberate: false) },
                    // Find marks every visible match and highlights the current one stronger.
                    onHighlight: { highlights in session.navigation.showFindHighlights(highlights) })
            )
            .onChange(of: isOutlinePresented) { _, presented in
                // The outline has find of its own.
                if presented { closeFind() }
                session.navigation.isOutlinePresented = presented
                if presented {
                    Task { await session.navigation.refresh() }
                }
            }
            .task(id: ObjectIdentifier(session)) {
                // A result in a column opens the column editor at it; the sheet goes first.
                session.navigation.onOpenColumn = { [weak navigation = session.navigation] group, column, block in
                    // One editor at a time: a reply arriving while one is up (a card tap) is dropped.
                    guard openColumns == nil, pendingColumnJump == nil else {
                        navigation?.columnEditorClosed()
                        return
                    }
                    let jump = ColumnJump(group: group, column: column, block: block)
                    if outlinePresentedBinding.wrappedValue {
                        pendingColumnJump = jump
                        outlinePresentedBinding.wrappedValue = false
                    } else {
                        openColumns = columnEditor(group, target: (column, block))
                    }
                }
                if let documentID {
                    session.navigation.enableReadingPosition(
                        store: readingPositions ?? ReadingPositionStore(), serverOrigin: serverOrigin,
                        documentID: documentID)
                }
                session.navigation.documentTitle = documentTitle
                await session.navigation.refresh()
                openedFromSearch = openFind()
                if !openedFromSearch { session.navigation.restore() }
            }
            .onDisappear {
                findTask?.cancel()
                linkCoordinator.cancel()
                persistReadingPosition()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase != .active { persistReadingPosition() }
            }
            .onChange(of: isOffline) { _, _ in
                session.input?.refreshInlinePicker()
            }
            .modifier(
                NativeStandaloneChromeModifier(
                    enabled: showsStandaloneChrome,
                    hasUnsupportedRoot: session.hasUnsupportedRoot,
                    title: title,
                    outlineTitle: loc[.outline_title],
                    peers: session.awareness?.peers,
                    isOffline: isOffline,
                    saveStatus: saveStatus,
                    saveFailureDetail: saveFailureDetail,
                    saveFailureOffersRetry: saveFailureOffersRetry,
                    onOutline: { presentOutline(focusingFind: false) },
                    onSave: onSave
                )
            )
            .background(theme.colors.surfacePage)
    }
}

extension NativeEditorView {
    /// The column editor's model for group `groupID`, owned by this view while presented (PR12a).
    fileprivate func columnEditor(
        _ groupID: String, target: (column: String, block: String)? = nil
    ) -> ColumnEditorModel {
        let model = ColumnEditorModel(document: session, groupID: groupID, target: target)
        model.inlinePickerSource = inlinePickerSource
        model.onOpenDocument = { id, _ in openInlineDocument(id) }
        model.onClose = { [navigation = session.navigation] in
            navigation.columnEditorClosed()
            lastColumns = groupID
            openColumns = nil
        }
        return model
    }

    private func openInlineDocument(_ linkedID: UUID) {
        linkCoordinator.open(
            documentID: linkedID,
            currentDocumentID: documentID,
            resolve: resolveLinkedDocument,
            hasPresentedCover: hasPresentedNavigationCover,
            dismissCovers: dismissNavigationCovers,
            push: { document in onOpenDocument?(document) },
            // The page's own banner says so, but behind an open table or column editor.
            onFailed: {
                openColumns?.activeSession?.input?.refuse(.editor_error_open_link)
                if openTable != nil { failedTableLinks += 1 }
            }
        )
    }

    private func flushPendingLinkedDocument() {
        linkCoordinator.flushPendingIfReady(
            hasPresentedCover: hasPresentedNavigationCover,
            push: { document in onOpenDocument?(document) }
        )
    }

    @ViewBuilder
    private var emptyDocumentView: some View {
        ContentUnavailableView {
            Label {
                Text(loc[.editor_empty_title])
            } icon: {
                MaterialSymbol(.description, size: 52)
            }
        } description: {
            Text(loc[.editor_empty_body])
        }
    }

    /// A tap on a writable empty page's first line: enter editing, then focus
    /// the body once it is editable (the seed runs on begin editing).
    func handleEmptyBodyTap() {
        guard !isEditing, canEditDocument else { return }
        if let onRequestEdit {
            onRequestEdit()
        } else {
            session.setEditing(true)
        }
        if session.textView.isEditable {
            session.requestBodyFocusWhenReady()
        }
    }

    private func requestEditIfWritable() {
        guard !isEditing, canEditDocument else { return }
        onRequestEdit?()
    }

    private func syncEditingAndChecklistPresentation(editing: Bool, scrollSurvivor: Bool) {
        session.setEditing(editing)
        if editing {
            cancelAllSettleTasks()
            checklistSettling.removeAll()
            // Every block shows again: the rows arriving above the reader must not move the
            // text under them.
            _ = session.setChecklistPresentation(
                hidesCompleted: false, settlingIDs: [], keepsReadingPlace: scrollSurvivor)
        } else {
            applyReadingChecklistPresentation(
                hidesCompleted: hidesCompleted.wrappedValue, scrollSurvivor: scrollSurvivor)
        }
    }

    private func hidesCompletedDidChange(_ hides: Bool) {
        // Reading the stored choice for a document that just opened lands here too, already applied.
        guard hides != session.surface.hidesCompletedChecklists else { return }
        revealFocusRequest = false
        if !hides {
            cancelAllSettleTasks()
            checklistSettling.removeAll()
        }
        guard !isEditing else { return }
        // Remembered per document on this device; only the on state is stored, so "Show
        // completed" forgets it. After the editing guard: editing never changes the stored
        // choice — its controls are reading-only anyway.
        if let documentID {
            (hideCompletedStore ?? HideCompletedStore()).setHidden(
                hides, serverOrigin: serverOrigin, documentID: documentID)
        }
        applyReadingChecklistPresentation(hidesCompleted: hides, scrollSurvivor: hides)
    }

    private func applyReadingChecklistPresentation(hidesCompleted: Bool, scrollSurvivor: Bool) {
        let settlingIDs = hidesCompleted ? checklistSettling.ids : []
        let survivorID =
            (hidesCompleted && scrollSurvivor)
            ? session.textView.readingBlockID().flatMap {
                session.surface.survivingVisibleBlockID(
                    around: $0, nextHidesCompleted: hidesCompleted, settlingIDs: settlingIDs)
            } : nil
        let changed = session.setChecklistPresentation(
            hidesCompleted: hidesCompleted, settlingIDs: settlingIDs, keepsReadingPlace: !hidesCompleted)
        if changed, let survivorID {
            session.textView.layoutIfNeeded()
            _ = session.textView.scroll(toBlock: survivorID, surface: session.surface)
        }
    }

    private func handleCheckboxToggle(blockID: String) {
        guard !isEditing, hidesCompleted.wrappedValue,
            let position = session.surface.rangeIndex.position(for: blockID),
            session.surface.blocks.indices.contains(position)
        else {
            _ = session.input?.toggleCheckbox(blockID: blockID)
            return
        }
        let wasChecked = NativeTextSurface.isCheckedChecklist(session.surface.blocks[position])
        guard !wasChecked else {
            checklistSettleTasks.removeValue(forKey: blockID)?.cancel()
            checklistSettling.cancel(blockID)
            _ = session.setChecklistPresentation(hidesCompleted: true, settlingIDs: checklistSettling.ids)
            _ = session.input?.toggleCheckbox(blockID: blockID)
            return
        }
        checklistSettleTasks.removeValue(forKey: blockID)?.cancel()
        let token = checklistSettling.begin(blockID)
        _ = session.setChecklistPresentation(hidesCompleted: true, settlingIDs: checklistSettling.ids)
        guard session.input?.toggleCheckbox(blockID: blockID) == true else {
            checklistSettling.cancel(blockID)
            _ = session.setChecklistPresentation(hidesCompleted: true, settlingIDs: checklistSettling.ids)
            return
        }
        let delay = DocsMotion.checklistSettleDelay(reduceMotion: reduceMotion)
        let targetSession = session
        checklistSettleTasks[blockID] = Task { @MainActor in
            if delay > .zero {
                try? await Task.sleep(for: delay)
            }
            checklistSettleTasks.removeValue(forKey: blockID)
            guard !Task.isCancelled, targetSession === session else { return }
            guard checklistSettling.finish(blockID, token: token) else { return }
            guard !isEditing, hidesCompleted.wrappedValue else { return }
            let survivorID = session.textView.readingBlockID().flatMap {
                session.surface.survivingVisibleBlockID(
                    around: $0, nextHidesCompleted: true, settlingIDs: checklistSettling.ids)
            }
            let changed = session.setChecklistPresentation(
                hidesCompleted: true, settlingIDs: checklistSettling.ids)
            if changed {
                revealFocusRequest = true
                if let survivorID {
                    session.textView.layoutIfNeeded()
                    _ = session.textView.scroll(toBlock: survivorID, surface: session.surface)
                }
            }
        }
    }

    private func cancelAllSettleTasks() {
        for task in checklistSettleTasks.values {
            task.cancel()
        }
        checklistSettleTasks.removeAll()
    }

    private func hasPresentedNavigationCover() -> Bool {
        openTable != nil || openColumns != nil || openMedia != nil || openSource != nil || linkTarget != nil
            || isOutlinePresented
    }

    private func dismissNavigationCovers() {
        pendingColumnJump = nil
        lastTable = nil
        openTable = nil
        openMedia = nil
        lastSource = nil
        openSource = nil
        linkTarget = nil
        outlinePresentedBinding.wrappedValue = false
        if let columns = openColumns {
            columns.close()
        }
        lastColumns = nil
    }

    fileprivate func presentOutline(focusingFind: Bool) {
        outlineFocusesFindBinding.wrappedValue = focusingFind
        session.navigation.isOutlinePresented = true
        outlinePresentedBinding.wrappedValue = true
        Task { await session.navigation.refresh() }
    }

    /// A page opened from a search result starts at its match, or at its top, instead of where it was
    /// left. False when it was not opened from one.
    fileprivate func openFind() -> Bool {
        // Taken even when it cannot be shown, so it does not jump the page later.
        guard let query = findIntent?.consume(), !isEditing, !isOutlinePresented else { return false }
        closeFind()
        let navigation = session.navigation
        // Navigation follows the page's edits while find is up, as it does for the outline.
        navigation.isOutlinePresented = true
        findTask = Task {
            await navigation.refresh()
            // This device's copy shows before the server's newer text, which may hold the match: look
            // again as it lands, unless the reader has moved on.
            let deadline = ContinuousClock.now + .seconds(10)
            var searched: [EditorBlock]?
            while !Task.isCancelled {
                guard searched == nil || (ContinuousClock.now < deadline && navigation.isAtTop) else {
                    return closeFind()
                }
                if navigation.blocks != searched {
                    searched = navigation.blocks
                    if let found = openingFindQuery(
                        for: query, in: navigation.blocks, cardBlockIDs: navigation.cardBlockIDs)
                    {
                        navigation.openedFind = OpenedFind(query: found)
                        findTask = nil
                        return
                    }
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
        }
        return true
    }

    fileprivate func persistReadingPosition() {
        if openedFromSearch, !session.navigation.isAtTop { session.navigation.noteDeliberateJump() }
        session.navigation.persist()
    }

    fileprivate func closeFind() {
        findTask?.cancel()
        findTask = nil
        session.navigation.openedFind = nil
        session.navigation.isOutlinePresented = false
    }

    /// A heading, a find match or the title: the reader chose where to be.
    fileprivate func jump(
        _ target: EditorScrollTarget, deliberate: Bool = true, movesVoiceOver: Bool? = nil
    ) {
        session.navigation.noteDeliberateJump()
        Task {
            await session.navigation.jump(to: target, deliberate: deliberate, movesVoiceOver: movesVoiceOver)
        }
    }

    /// The "Back to top" offer after a restore, over the native text.
    @ViewBuilder fileprivate var backToTopOffer: some View {
        ZStack {
            if session.navigation.reading?.offersBackToTop == true {
                BackToTopPill(title: loc[.editor_back_to_top], accessibilityLabel: loc[.editor_back_to_top_a11y]) {
                    session.navigation.backToTop()
                }
                .padding(.bottom, DocsSpacing.spaceBase)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
                .accessibilityIdentifier("nativeEditor.backToTop")
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: session.navigation.reading?.offersBackToTop)
    }

    /// Uncommitted IME text is never inserted silently: the user chooses.
    fileprivate func recoveryBanner(_ recovery: ProvisionalRecovery, input: NativeInputCoordinator) -> some View {
        let message = loc[
            recovery.state == .orphaned
                ? .native_editor_composition_orphaned : .native_editor_recovery_interrupted]
        return VStack(alignment: .leading, spacing: DocsSpacing.spaceXS) {
            Text(message)
                .font(.footnote)
                .foregroundStyle(theme.colors.textSecondary)
            Text(recovery.text)
                .font(.body)
                .lineLimit(3)
                .accessibilityIdentifier("nativeEditor.recovery.text")
            HStack(spacing: DocsSpacing.spaceSM) {
                Button {
                    input.insertRecovery(recovery)
                } label: {
                    Text(loc[.native_editor_recovery_insert])
                        .frame(minWidth: DocsSpacing.rowMinHeight, minHeight: DocsSpacing.rowMinHeight)
                        .contentShape(Rectangle())
                }
                // A page that takes no text (read-only, or stopped after a failure) cannot insert it.
                .disabled(!isEditing || input.isFrozen)
                .accessibilityIdentifier("nativeEditor.recovery.insert")
                Button {
                    input.copyRecovery(recovery)
                } label: {
                    Text(loc[.native_editor_recovery_copy])
                        .frame(minWidth: DocsSpacing.rowMinHeight, minHeight: DocsSpacing.rowMinHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("nativeEditor.recovery.copy")
                Spacer()
                Button(role: .destructive) {
                    input.discardRecovery(recovery)
                } label: {
                    Text(loc[.native_editor_recovery_discard])
                        .frame(minWidth: DocsSpacing.rowMinHeight, minHeight: DocsSpacing.rowMinHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityIdentifier("nativeEditor.recovery.discard")
            }
            .font(.footnote.weight(.semibold))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DocsSpacing.gutter)
        .padding(.vertical, DocsSpacing.spaceSM)
        .background(theme.colors.surfacePage)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nativeEditor.recovery")
        .announcedToVoiceOver(message)
    }
}

/// Where a find or outline result in a column opens the column editor (PR12c).
private struct ColumnJump {
    var group: String
    var column: String
    var block: String
}

/// The Attach menu's choices: the slash menu's media blocks, with File standing
/// in for the file block (its inspector holds the file importer). Photos and
/// videos are the menu's own picker, not a block.
private enum NativeAttachChoice: String, CaseIterable, Identifiable {
    case file, audio, pdf

    var id: String { rawValue }

    var node: String {
        switch self {
        case .file: "file"
        case .audio: "audio"
        case .pdf: "pdf"
        }
    }

    var titleKey: L10nKey {
        switch self {
        case .file: .editor_slash_file
        case .audio: .editor_slash_audio
        case .pdf: .editor_slash_pdf
        }
    }

    /// The row's glyph, from the bundled Material Symbols subset. Audio and PDF have
    /// no glyph in it yet (`graphic_eq` and `picture_as_pdf` are the ones they need).
    var icon: Image {
        switch self {
        case .file: MaterialIcon.description.templateImage(pointSize: 22)
        case .audio: Image(systemName: "waveform")
        case .pdf: Image(systemName: "doc.richtext")
        }
    }
}

/// Whether the floating formatting bar fits its buttons and centres (a regular width), rather
/// than stretching across the page as a scrolling strip (a compact one).
func formattingBarFitsItsButtons(sizeClass: UserInterfaceSizeClass?) -> Bool {
    sizeClass == .regular
}

/// A formatting bar circle's style letter (U, S, A): Dynamic Type's size, capped so a letter
/// cannot grow past the fixed `controlHeight` circle it sits in — the bar's glyphs, in the same
/// circles, do not scale either.
func formattingBarLetterSize(scaled: CGFloat, circle: CGFloat = DocsSpacing.controlHeight) -> CGFloat {
    min(scaled, circle - DocsSpacing.spaceBase)
}

/// Where Undo and Redo sit: in the bar's row, except on a regular-width iPad, where they move up
/// beside Done (the bar is a thumb's reach away there, and the navigation bar has room). The Mac
/// keeps the Edit menu's ⌘Z and neither surface.
func nativeHistorySurfaces(isMac: Bool, sizeClass: UserInterfaceSizeClass?) -> (bar: Bool, toolbar: Bool) {
    guard !isMac else { return (bar: false, toolbar: false) }
    return sizeClass == .regular ? (bar: false, toolbar: true) : (bar: true, toolbar: false)
}

/// Undo and Redo as the navigation bar's pair: the bar's own two buttons, kept in step with the
/// same history flags, for where the bar is out of reach.
struct NativeHistoryToolbarPair: View {
    let input: NativeInputCoordinator
    let loc: LocalizationStore

    var body: some View {
        HStack(spacing: DocsSpacing.spaceXS) {
            button("undo", .editor_format_undo, icon: .undo, enabled: input.canUndo) { _ = input.undo() }
            // No redo glyph in the bundled icon subset: the undo arrow turned round.
            button("redo", .editor_format_redo, icon: .undo, flipped: true, enabled: input.canRedo) {
                _ = input.redo()
            }
        }
    }

    private func button(
        _ id: String, _ label: L10nKey, icon: MaterialIcon, flipped: Bool = false, enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) { ToolbarIcon(icon, flipped: flipped) }
            .buttonBorderShape(.circle)
            .disabled(!enabled)
            .accessibilityLabel(loc[label])
            .accessibilityInputLabels([loc[label]])
            .accessibilityIdentifier("nativeEditor.format.\(id)")
    }
}

/// The native editor's formatting bar: the shared tokens and labels over the
/// selection's marks. Each action is at most one durable command.
struct NativeFormattingBar: View {
    let input: NativeInputCoordinator
    /// False while the title field holds focus: every mark and insert here would land on the
    /// body's selection instead of the title being edited.
    var actsOnBody = true
    let editLink: (NativeLinkTarget) -> Void
    @Environment(LocalizationStore.self) private var loc
    @Environment(\.docsTheme) private var theme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var showsBlockMenu = false
    @State private var showsPhotoPicker = false
    @State private var pickedMedia: [PhotosPickerItem] = []
    @State private var edgeFade = ScrollEdgeFade()
    /// The style letters' size, from today's body size on this platform (the Mac's chrome body is
    /// smaller than the document's), capped to the circle by `formattingBarLetterSize`.
    @ScaledMetric(relativeTo: .body) private var letterSize: CGFloat =
        DocsPlatform.isMac ? DocsTypographySpec.macChromeSize(.body) : DocsTypographySpec.body.size

    var body: some View {
        bar
            .disabled(!actsOnBody)
            .photosPicker(
                isPresented: $showsPhotoPicker, selection: $pickedMedia,
                maxSelectionCount: NativeMediaDropPaste.maxItemsPerOperation,
                matching: .any(of: [.images, .videos])
            )
            .onChange(of: pickedMedia) { _, items in
                // A cancelled pick settles empty: nothing is inserted.
                guard !items.isEmpty else { return }
                pickedMedia = []
                input.insertPickedMedia(items.map(Self.pickedMedia))
            }
    }

    @ViewBuilder private var bar: some View {
        if DocsPlatform.isMac {
            // The Mac's strip under the title bar: centred groups on the canvas, a hairline below.
            GeometryReader { proxy in
                ScrollView(.horizontal) { items.frame(minWidth: proxy.size.width, minHeight: proxy.size.height) }
                    .scrollIndicators(.hidden)
            }
            .frame(height: Self.macStripHeight)
            .background(theme.colors.surfacePage)
            .overlay(alignment: .bottom) { Divider() }
        } else if formattingBarFitsItsButtons(sizeClass: horizontalSizeClass) {
            // The iPad's page is wide enough that a full-width capsule reads as an empty band: the
            // bar hugs its buttons and sits centred instead, and takes the scrolling strip back
            // when large text stops them fitting.
            HStack(spacing: 0) {
                Spacer(minLength: 0)
                ViewThatFits(in: .horizontal) {
                    floatingBar
                    scrollingBar
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.bottom, DocsSpacing.space2xs)
        } else {
            scrollingBar
                .padding(.horizontal, DocsSpacing.gutter)
                .padding(.bottom, DocsSpacing.space2xs)
        }
    }

    /// The bar's buttons in their glass capsule, hugging what they hold.
    private var floatingBar: some View {
        items
            .padding(.horizontal, DocsSpacing.space2xs)
            .padding(.vertical, DocsSpacing.space3xs)
            .glassEffect(.regular, in: Capsule())
    }

    /// The compact width's full-width strip, which scrolls once the buttons pass the screen edge.
    private var scrollingBar: some View {
        HStack(spacing: DocsSpacing.space2xs) {
            ScrollView(.horizontal) { items }
                .scrollIndicators(.hidden)
                .onScrollGeometryChange(for: ScrollEdgeFade.self) {
                    ScrollEdgeFade(
                        offset: $0.contentOffset.x, contentWidth: $0.contentSize.width,
                        containerWidth: $0.containerSize.width)
                } action: { _, fade in
                    edgeFade = fade
                }
                .mask { edgeFadeMask }
                .padding(.horizontal, DocsSpacing.space2xs)
                .padding(.vertical, DocsSpacing.space3xs)
                .glassEffect(.regular, in: Capsule())
            // iPhone and iPad have no menu bar or ⌘Z: a block, a table row or a whole selection
            // deleted in one command would otherwise have no way back but the shake gesture. The
            // pair stays put while the rest scrolls; a regular-width iPad has it beside Done.
            if showsHistory {
                HStack(spacing: DocsSpacing.space4xs) { history }
                    .padding(.horizontal, DocsSpacing.space2xs)
                    .padding(.vertical, DocsSpacing.space3xs)
                    .glassEffect(.regular, in: Capsule())
            }
        }
    }

    /// Fades the row where it goes on past the bar, so a half-shown control reads as more to scroll.
    private var edgeFadeMask: some View {
        HStack(spacing: 0) {
            LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: edgeFade.leading ? ScrollEdgeFade.width : 0)
            Color.black
            LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                .frame(width: edgeFade.trailing ? ScrollEdgeFade.width : 0)
        }
    }

    /// The Mac strip's height: a control (32pt on the Mac) plus 6pt above and below.
    static let macStripHeight: CGFloat = DocsSpacing.controlHeight + 12

    /// The Mac strip separates the block, text, colour and indent groups; the floating bar does not.
    @ViewBuilder private var groupSeparator: some View {
        if DocsPlatform.isMac {
            Divider().frame(height: DocsSpacing.spaceBase).padding(.horizontal, DocsSpacing.space3xs)
        }
    }

    private var items: some View {
        HStack(spacing: DocsSpacing.space4xs) {
            style
            // The block menu and Attach after it: they act on the block, the rest on text.
            button(id: "block", label: loc[.native_editor_block_actions], isOn: false) {
                showsBlockMenu = true
            } glyph: {
                MaterialSymbol(.more_horiz, size: 20, scales: false)
            }
            .popover(isPresented: $showsBlockMenu) {
                NativeBlockMenu(input: input) { showsBlockMenu = false }
                    .environment(loc)
            }
            attach
            if showsHistory { indents }
            groupSeparator
            toggle("bold", label: .editor_format_bold) { MaterialSymbol(.format_bold, size: 20, scales: false) }
            toggle("italic", label: .editor_format_italic) {
                MaterialSymbol(.format_italic, size: 20, scales: false)
            }
            toggle("underline", label: .native_editor_format_underline) { Text(verbatim: "U").underline() }
            toggle("strike", label: .native_editor_format_strike) { Text(verbatim: "S").strikethrough() }
            toggle("code", label: .native_editor_format_code) {
                MaterialSymbol(.data_object, size: 20, scales: false)
            }
            button(id: NativeMark.link, label: loc[.editor_format_link], isOn: isOn(NativeMark.link)) {
                if let target = input.linkTarget() { editLink(target) }
            } glyph: {
                MaterialSymbol(.link, size: 20, scales: false)
            }
            .disabled(!input.takesMarks)
            groupSeparator
            colors(NativeMark.textColor, label: .native_editor_format_text_color) {
                Text(verbatim: "A")
            }
            colors(NativeMark.backgroundColor, label: .native_editor_format_background_color) {
                Text(verbatim: "A").padding(.horizontal, 4).background(theme.colors.brandFillSubtle)
            }
            if !showsHistory {
                groupSeparator
                indents
            }
        }
    }

    /// Before bold on the bar that scrolls, where the end is out of reach; last where it all shows.
    @ViewBuilder private var indents: some View {
        button(id: "outdent", label: loc[.editor_format_outdent], isOn: false, action: { input.outdent() }) {
            MaterialSymbol(.format_indent_decrease, size: 20, scales: false)
        }
        button(id: "indent", label: loc[.editor_format_indent], isOn: false, action: { input.indent() }) {
            MaterialSymbol(.format_indent_increase, size: 20, scales: false)
        }
    }

    /// The compact widths' bar, off the Mac: it scrolls, and carries undo and redo itself.
    private var showsHistory: Bool {
        nativeHistorySurfaces(isMac: DocsPlatform.isMac, sizeClass: horizontalSizeClass).bar
    }

    /// The style menu: the slash menu's types and inserts over one native menu, so a block can be
    /// converted from anywhere in it rather than from an empty paragraph typed "/".
    private var style: some View {
        MacHoverControl(label: loc[.editor_format_style]) { isHovered in
            Menu {
                NativeTextStyleMenuContent(input: input)
                    .environment(loc)
            } label: {
                circle(isOn: false, isHovered: isHovered) { Text(verbatim: "Aa") }
            }
            .modifier(MacPlainMenu())
        }
        .accessibilityValue(currentStyleTitle)
        .accessibilityIdentifier("nativeEditor.format.style")
        // No selection: no command converts several blocks at once.
        .disabled(!input.canApplyStyle)
    }

    /// The current type's own name, for VoiceOver; empty where the block is not one of the menu's.
    private var currentStyleTitle: String {
        NativeInputCoordinator.slashItems
            .first { $0.id == input.caretStyleItemID }
            .map { loc[$0.titleKey] } ?? ""
    }

    /// Undo and Redo, enabled from the editor's history — the same state UIKit's own undo route
    /// reads (`NativeUndoManager`). Each is one durable step on the engine.
    private var history: some View {
        Group {
            button(id: "undo", label: loc[.editor_format_undo], isOn: false, action: { input.undo() }) {
                MaterialSymbol(.undo, size: 20, scales: false)
            }
            .opacity(input.canUndo ? 1 : 0.4)
            .disabled(!input.canUndo)
            button(id: "redo", label: loc[.editor_format_redo], isOn: false, action: { input.redo() }) {
                // No redo glyph in the bundled icon subset: the undo arrow turned round.
                MaterialSymbol(.undo, size: 20, scales: false).scaleEffect(x: -1)
            }
            .opacity(input.canRedo ? 1 : 0.4)
            .disabled(!input.canRedo)
        }
    }

    private func isOn(_ key: String) -> Bool { input.activeMarks.contains { $0.key == key } }

    /// The Attach menu: Photos & videos opens the photo library straight away
    /// (up to ten items, each its own block); the rest are the slash menu's
    /// media blocks, with File standing in for the file block (its inspector
    /// holds the file importer). Each goes where a paste would.
    private var attach: some View {
        MacHoverControl(label: loc[.editor_format_attach]) { isHovered in
            Menu {
                Button {
                    showsPhotoPicker = true
                } label: {
                    Label {
                        Text(loc[.native_editor_attach_photos])
                    } icon: {
                        // Material's `photo_library` is not in the subset; `image` is its photo.
                        MaterialIcon.image.templateImage(pointSize: 22)
                    }
                }
                .disabled(!input.canInsertMediaBlock || !input.canAcceptMediaDrop)
                ForEach(NativeAttachChoice.allCases) { choice in
                    Button {
                        input.insertMediaBlock(node: choice.node)
                    } label: {
                        Label {
                            Text(loc[choice.titleKey])
                        } icon: {
                            choice.icon
                        }
                    }
                    .disabled(!input.canInsertMediaBlock)
                }
            } label: {
                circle(isOn: false, isHovered: isHovered) { MaterialSymbol(.attach_file, size: 20, scales: false) }
            }
            .modifier(MacPlainMenu())
        }
        .accessibilityIdentifier("nativeEditor.format.attach")
    }

    /// A picked item as the block it becomes: an image when any of its types is
    /// an image (a Live Photo lists its paired movie too), a video when only a
    /// movie type is offered, anything else an image. A video is copied out of
    /// the picker's temporary file before the transfer returns, then read and
    /// removed.
    private static func pickedMedia(_ item: PhotosPickerItem) -> (node: String, source: NativeMediaUploads.Source) {
        guard pickedNode(for: item.supportedContentTypes) == "video" else {
            return ("image", .photo { try await item.loadTransferable(type: Data.self) })
        }
        return (
            "video",
            .file {
                guard let picked = try await item.loadTransferable(type: PickedVideoFile.self) else { return nil }
                defer { try? FileManager.default.removeItem(at: picked.url.deletingLastPathComponent()) }
                return try loadPickedAttachmentFile(at: picked.url)
            }
        )
    }

    /// The block a picked item becomes, from its offered types (see `pickedMedia`).
    static func pickedNode(for types: [UTType]) -> String {
        !types.contains(where: { $0.conforms(to: .image) }) && types.contains(where: { $0.conforms(to: .movie) })
            ? "video" : "image"
    }

    private func toggle(_ key: String, label: L10nKey, @ViewBuilder glyph: @escaping () -> some View) -> some View {
        button(id: key, label: loc[label], isOn: isOn(key), action: { input.toggleMark(key) }, glyph: glyph)
            .disabled(!input.takesMarks)
    }

    static func activeColorName(for key: String, in marks: [TextMark]) -> String? {
        guard let raw = marks.first(where: { $0.key == key }).flatMap({ NativeMark.colorName(from: $0.valueJSON) }),
            raw != "default", NativeMark.colors.contains(raw)
        else { return nil }
        return raw
    }

    static func colorLabelKey(for name: String?) -> L10nKey {
        name.flatMap { colorLabels[$0] } ?? .native_editor_color_default
    }

    private func colors(_ key: String, label: L10nKey, @ViewBuilder glyph: @escaping () -> some View) -> some View {
        let active = Self.activeColorName(for: key, in: input.activeMarks)
        let activeTitle = loc[Self.colorLabelKey(for: active)]
        return MacHoverControl(label: loc[label]) { isHovered in
            Menu {
                Toggle(
                    loc[.native_editor_color_default],
                    isOn: Binding(get: { active == nil }, set: { _ in input.setColor(key, name: nil) })
                )
                ForEach(NativeMark.colors, id: \.self) { name in
                    Toggle(
                        loc[Self.colorLabels[name] ?? .native_editor_color_default],
                        isOn: Binding(get: { active == name }, set: { _ in input.setColor(key, name: name) })
                    )
                }
            } label: {
                circle(isOn: active != nil, isHovered: isHovered, glyph: glyph)
            }
            .modifier(MacPlainMenu())
        }
        .disabled(!input.takesMarks)
        .accessibilityValue(activeTitle)
        .accessibilityIdentifier("nativeEditor.format.\(key)")
    }

    private func button(
        id: String, label: String, isOn: Bool, action: @escaping () -> Void,
        @ViewBuilder glyph: @escaping () -> some View
    ) -> some View {
        MacHoverControl(label: label) { isHovered in
            Button(action: action) { circle(isOn: isOn, isHovered: isHovered, glyph: glyph) }
                .buttonStyle(.plain)
        }
        .accessibilityAddTraits(isOn ? .isSelected : [])
        .accessibilityIdentifier("nativeEditor.format.\(id)")
    }

    /// The control-sized circle (44pt, 32pt on the Mac); the brand fill marks a mark that is on.
    /// Only the style letters draw with this font — a `MaterialSymbol` brings its own.
    private func circle(isOn: Bool, isHovered: Bool, @ViewBuilder glyph: () -> some View) -> some View {
        glyph()
            .font(.system(size: formattingBarLetterSize(scaled: letterSize), weight: .semibold))
            .frame(width: DocsSpacing.controlHeight, height: DocsSpacing.controlHeight)
            .foregroundStyle(isOn ? theme.colors.textBrand : theme.colors.textPrimary)
            .background(isOn ? theme.colors.accentTint : isHovered ? theme.colors.surfaceMuted : .clear)
            .clipShape(Circle())
            .contentShape(Circle())
    }

    private static let colorLabels: [String: L10nKey] = [
        "gray": .native_editor_color_gray, "brown": .native_editor_color_brown, "red": .native_editor_color_red,
        "orange": .native_editor_color_orange, "yellow": .native_editor_color_yellow,
        "green": .native_editor_color_green, "blue": .native_editor_color_blue,
        "purple": .native_editor_color_purple, "pink": .native_editor_color_pink,
    ]
}

/// An upload or typing refusal over the text, on the same pill as the other editor notices: bare
/// text ran into the page behind it.
struct NativeEditorNotice: View {
    let text: String
    @Environment(\.docsTheme) private var theme

    var body: some View {
        EditorNoticeLabel(icon: .warning, title: text, foreground: theme.colors.textPrimary)
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.vertical, DocsSpacing.space2xs)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(text)
            .accessibilityAddTraits(.isStaticText)
            .announcedToVoiceOver(text)
    }
}

/// A formatting control's name and pointer state on the Mac, as `IconButton` has them.
private struct MacHoverControl<Content: View>: View {
    let label: String
    @ViewBuilder let content: (_ isHovered: Bool) -> Content
    @State private var isHovered = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        content(isHovered && isEnabled)
            .macHover($isHovered)
            .accessibilityLabel(label)
            // The bar's controls are glyphs only, so Voice Control needs the words.
            .accessibilityInputLabels([label])
            .help(label)
    }
}

/// Which ends of a scrolling row have more behind them.
struct ScrollEdgeFade: Equatable {
    var leading = false
    var trailing = false

    static let width: CGFloat = 24

    /// A point of slack: a row resting at its end can be a fraction short of it.
    init(offset: CGFloat = 0, contentWidth: CGFloat = 0, containerWidth: CGFloat = 0) {
        leading = offset > 1
        trailing = offset + containerWidth < contentWidth - 1
    }
}

/// On the Mac a `Menu` draws as a bordered pop-up button with a chevron; the strip's menus look like
/// its other buttons instead. On iPhone and iPad a disabled menu keeps its label at full strength, so
/// it is faded as the plain buttons beside it are.
private struct MacPlainMenu: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        if DocsPlatform.isMac {
            content.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        } else {
            content.opacity(isEnabled ? 1 : 0.5)
        }
    }
}

/// The block menu (PR06d): the caret block's actions, worked out when it is
/// shown; an action the engine would refuse is disabled. Each is at most one
/// durable command.
private struct NativeBlockMenu: View {
    let input: NativeInputCoordinator
    let dismiss: () -> Void
    @Environment(LocalizationStore.self) private var loc
    @Environment(\.docsTheme) private var theme

    /// The media block whose inspector opens once the menu has gone.
    @State private var mediaOptions: String?

    var body: some View {
        let available = Set(input.availableBlockActions())
        // Above the keyboard on a small phone, or at large text, the rows are taller than the space.
        ViewThatFits(in: .vertical) {
            rows(available)
            ScrollView { rows(available) }
        }
        .presentationCompactAdaptation(.popover)
        // After the popover is gone: a sheet asked for while it dismisses would not show.
        .onDisappear {
            if let mediaOptions { input.requestedMedia = mediaOptions }
        }
    }

    private func rows(_ available: Set<NativeBlockAction>) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // A media block's settings (its card's Options button).
            if let media = input.mediaOptionsTarget() {
                Button {
                    mediaOptions = media
                    dismiss()
                } label: {
                    Text(loc[.editor_action_options])
                        .font(DocsFont.body)
                        .frame(maxWidth: .infinity, minHeight: DocsSpacing.rowMinHeight, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(theme.colors.textPrimary)
                .accessibilityIdentifier("nativeEditor.block.mediaOptions")
            }
            ForEach(NativeBlockAction.allCases, id: \.self) { action in
                row(action, isAvailable: available.contains(action))
            }
        }
        .padding(.horizontal, DocsSpacing.spaceBase)
        .padding(.vertical, DocsSpacing.space2xs)
    }

    private func row(_ action: NativeBlockAction, isAvailable: Bool) -> some View {
        Button(role: action == .delete ? .destructive : nil) {
            dismiss()
            input.performBlockAction(action)
        } label: {
            Text(loc[action.labelKey])
                .font(DocsFont.body)
                .frame(maxWidth: .infinity, minHeight: DocsSpacing.rowMinHeight, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isAvailable ? theme.colors.textPrimary : theme.colors.textTertiary)
        .disabled(!isAvailable)
        .accessibilityIdentifier("nativeEditor.block.\(action.rawValue)")
    }
}

extension NativeEditorLabels {
    /// The document's labels, localized: every native text view's chrome
    /// (the document's and, PR12a, each column's).
    @MainActor static func document(_ loc: LocalizationStore) -> NativeEditorLabels {
        NativeEditorLabels(
            preservedBlock: loc[.native_editor_preserved_block],
            unknownBlock: loc[.native_editor_unknown_block],
            pageBreak: loc[.native_editor_page_break], codeLanguage: loc[.native_editor_code_language],
            markDone: loc[.editor_checklist_done_a11y], markNotDone: loc[.editor_checklist_not_done_a11y],
            done: loc[.editor_checklist_state_done_a11y],
            notDone: loc[.editor_checklist_state_not_done_a11y], toggle: loc[.native_editor_toggle],
            expanded: loc[.native_editor_toggle_expanded],
            collapsed: loc[.native_editor_toggle_collapsed], peerCursor: loc[.native_editor_peer_cursor],
            peerSelection: loc[.native_editor_peer_selection], peerFolded: loc[.native_editor_peer_folded],
            named: loc[.native_editor_attachment_named],
            image: loc[.editor_image_a11y], video: loc[.native_editor_video],
            audio: loc[.native_editor_audio], file: loc[.native_editor_file], pdf: loc[.native_editor_pdf],
            table: loc[.native_editor_table], tableMore: loc[.native_editor_table_more],
            columns: loc[.native_editor_columns], column: loc[.native_editor_column],
            columnsRotor: loc[.native_editor_columns_rotor], math: loc[.native_editor_math],
            diagram: loc[.native_editor_diagram], mathSource: loc[.native_editor_math_source],
            diagramSource: loc[.native_editor_diagram_source], sourceEmpty: loc[.native_editor_source_empty],
            openMathSource: loc[.native_editor_open_math_source], imageExternal: loc[.editor_image_external],
            imageExternalA11y: loc[.editor_image_external_a11y], imageOffline: loc[.editor_image_offline],
            imageFailed: loc[.editor_image_failed], videoExternal: loc[.editor_video_external],
            videoExternalA11y: loc[.editor_video_external_a11y], videoOffline: loc[.editor_video_offline],
            mediaEmpty: loc[.native_editor_media_empty],
            mediaUploading: loc[.native_editor_media_uploading],
            mediaUploadFailed: loc[.native_editor_media_upload_stopped],
            mediaUploadWaiting: loc[.native_editor_media_upload_queued],
            uploadElsewhere: loc[.native_editor_upload_elsewhere],
            mediaOptions: loc[.editor_action_options], mediaOffline: loc[.editor_attachment_offline],
            mediaFailed: loc[.editor_attachment_download_failed], mediaRetry: loc[.common_retry],
            mediaDismiss: loc[.editor_action_done],
            chipPage: loc[.native_editor_chip_page],
            chipMention: loc[.native_editor_chip_mention],
            chipUntitled: loc[.native_editor_chip_untitled],
            openLink: loc[.native_editor_open_link],
            blockMenu: loc[.native_editor_block_actions],
            blockActions: Dictionary(
                uniqueKeysWithValues: NativeBlockAction.allCases.map { ($0, loc[$0.labelKey]) }),
            pasteAndMatchStyle: loc[.native_editor_paste_and_match_style],
            dragHandle: loc[.native_editor_drag_handle],
            dragMovedToTop: loc[.native_editor_drag_moved_to_top],
            dragMovedBefore: loc[.native_editor_drag_moved_before],
            dragMovedAfter: loc[.native_editor_drag_moved_after],
            dragMovedInside: loc[.native_editor_drag_moved_inside],
            dragNestedCount: loc[.native_editor_drag_nested_count],
            emptyHint: loc[.native_editor_empty_hint],
            startWriting: loc[.editor_start_writing],
            divider: loc[.editor_divider_a11y],
            paragraph: loc[.native_editor_block_paragraph],
            heading: loc[.native_editor_block_heading],
            callout: loc[.native_editor_block_callout],
            bulletList: loc[.editor_slash_bulleted_list],
            numberedList: loc[.editor_slash_numbered_list],
            checklist: loc[.editor_slash_checklist],
            quote: loc[.editor_slash_quote],
            codeBlock: loc[.editor_slash_code_block])
    }
}

/// Keeps standalone chrome (outline toolbar item, presence bar, save status, inline navigation title)
/// enabled only for direct `NativeEditorView` fixtures outside the `EditorView` document shell.
private struct NativeStandaloneChromeModifier: ViewModifier {
    let enabled: Bool
    let hasUnsupportedRoot: Bool
    let title: String
    let outlineTitle: String
    let peers: [CollaborationPeer]?
    let isOffline: Bool
    let saveStatus: SaveStatusDisplay?
    let saveFailureDetail: String?
    let saveFailureOffersRetry: Bool
    let onOutline: () -> Void
    let onSave: () -> Void

    @ViewBuilder
    func body(content: Content) -> some View {
        if enabled {
            content
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button(action: onOutline) {
                            MaterialSymbol(.subject, size: 20, scales: false)
                        }
                        .accessibilityLabel(outlineTitle)
                        .help(outlineTitle)
                        .accessibilityIdentifier("nativeEditor.outline")
                        .disabled(hasUnsupportedRoot)
                    }
                    // Collaborators on the scope's live socket (PR10); stale offline.
                    if let peers, presentedPeerCount(peerCount: peers.count, isOffline: isOffline) != nil {
                        ToolbarItem(placement: .topBarTrailing) {
                            PresenceBar(peers: peers).accessibilityIdentifier("nativeEditor.presence")
                        }
                    }
                    if let saveStatus, saveStatus != .none {
                        ToolbarItem(placement: .topBarTrailing) {
                            SaveStatusIndicator(
                                display: saveStatus, failureDetail: saveFailureDetail,
                                failureOffersRetry: saveFailureOffersRetry, onTap: onSave)
                        }
                    }
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
        } else {
            content
        }
    }
}

private struct NativeTextCanvas: UIViewControllerRepresentable {
    let session: NativeEditorSession
    let contentSize: UIContentSizeCategory
    let legibilityWeight: UILegibilityWeight
    let labels: NativeEditorLabels
    let theme: AppTheme
    let loc: LocalizationStore
    let images: ImageLoader?
    let posters: VideoPosterLoader?
    let attachments: AttachmentLoader?
    let serverOrigin: String
    let isOffline: Bool
    var uploads: NativeMediaUploads? = nil
    let onOpenTable: (String) -> Void
    let onOpenColumns: (String) -> Void
    var onOpenMedia: ((String) -> Void)? = nil
    var onOpenSource: ((NativeSourceRequest) -> Void)? = nil
    var uploadingBlocks: Set<String> = []
    var waitingUploads: Set<String> = []
    var failedUploads: Set<String> = []
    var documentTitle: (@MainActor (UUID) -> String?)? = nil
    var documentTitleVersion: EditorViewModel.DocumentTitleVersion? = nil
    var onOpenDocument: ((UUID, String) -> Void)? = nil
    var inlinePickerSource: NativeInlinePickerSource? = nil
    var headerContent: (() -> AnyView)? = nil
    var footerContent: (() -> AnyView)? = nil
    var onScrollInteraction: (() -> Void)? = nil
    var onRequestEdit: (() -> Void)? = nil
    var onToggleCheckbox: ((String) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIViewController(context: Context) -> NativeCanvasViewController {
        let controller = NativeCanvasViewController(textView: session.textView)
        updatePresentation(controller, coordinator: context.coordinator)
        return controller
    }

    func updateUIViewController(_ controller: NativeCanvasViewController, context: Context) {
        updatePresentation(controller, coordinator: context.coordinator)
    }

    private func updatePresentation(_ controller: NativeCanvasViewController, coordinator: Coordinator) {
        // Chrome only: neither reaches storage, so neither can write Yjs.
        session.textView.blockControls.theme = theme
        session.textView.blockControls.labels = labels
        session.textView.blockControls.images = images
        session.textView.blockControls.posters = posters
        session.textView.blockControls.attachments = attachments
        session.textView.blockControls.serverOrigin = serverOrigin
        session.input?.serverOrigin = serverOrigin
        session.input?.mediaUploads = uploads
        session.textView.blockControls.observedUploads = uploads
        session.textView.blockControls.isOffline = isOffline
        session.textView.blockControls.onOpenTable = onOpenTable
        session.textView.blockControls.onOpenColumns = onOpenColumns
        session.textView.blockControls.onOpenMedia = onOpenMedia
        session.textView.blockControls.onOpenSource = onOpenSource
        session.textView.blockControls.onOpenDocument = onOpenDocument
        session.textView.blockControls.uploadingBlocks = uploadingBlocks
        session.textView.blockControls.waitingUploads = waitingUploads
        session.textView.blockControls.failedUploads = failedUploads
        session.textView.blockControls.onToggleCheckbox = onToggleCheckbox
        session.textView.onRequestEdit = onRequestEdit
        session.navigation.documentTitle = documentTitle
        controller.updateAccessories(
            header: headerContent.map { AnyView($0().environment(\.docsTheme, theme).environment(loc)) },
            footer: footerContent.map { AnyView($0().environment(\.docsTheme, theme).environment(loc)) },
            onScrollInteraction: onScrollInteraction)
        coordinator.update(
            surface: session.surface, input: session.input, textView: session.textView,
            inlinePickerSource: inlinePickerSource,
            presentation: NativeTextPresentation(
                contentSize: contentSize, legibilityWeight: legibilityWeight, labels: labels),
            documentTitle: documentTitle,
            documentTitleVersion: documentTitleVersion,
            placeBeforeTraits: controller.takePlaceBeforeTraits())
    }

    @MainActor
    final class Coordinator {
        private weak var surface: NativeTextSurface?
        private var presentation: NativeTextPresentation?
        private var installedInlinePickerSource = false
        private var hadDocumentTitleProvider = false
        private var documentTitleVersion: EditorViewModel.DocumentTitleVersion?

        func update(
            surface: NativeTextSurface, input: NativeInputCoordinator?, textView: NativeTextView,
            inlinePickerSource: NativeInlinePickerSource?, presentation: NativeTextPresentation,
            documentTitle: (@MainActor (UUID) -> String?)?,
            documentTitleVersion: EditorViewModel.DocumentTitleVersion?,
            placeBeforeTraits: NativeTextView.ReadingPlace?
        ) {
            let surfaceChanged = self.surface !== surface
            // A new text size or legibility weight re-lays lines under the reader.
            let resizes =
                !surfaceChanged
                && self.presentation.map {
                    $0.contentSize != presentation.contentSize || $0.legibilityWeight != presentation.legibilityWeight
                } == true
            let place = resizes ? placeBeforeTraits ?? textView.readingPlace() : nil
            defer { if let place { textView.restore(place, surface: surface) } }
            if surfaceChanged {
                installedInlinePickerSource = false
            }
            if let inlinePickerSource, !installedInlinePickerSource {
                installedInlinePickerSource = true
                if textView.selectedRange == NSRange(location: 0, length: 0), input?.activeInlineTrigger == nil {
                    input?.inlinePickerSource = inlinePickerSource
                } else {
                    Task { @MainActor [weak input] in
                        input?.inlinePickerSource = inlinePickerSource
                    }
                }
            }
            let hasDocumentTitle = documentTitle != nil
            let titleProviderFirstSet = hasDocumentTitle && (!hadDocumentTitleProvider || surfaceChanged)
            let titleVersionChanged = hasDocumentTitle && documentTitleVersion != self.documentTitleVersion
            hadDocumentTitleProvider = hasDocumentTitle
            self.documentTitleVersion = documentTitleVersion
            // Wire the latest closure without walking storage on every keystroke.
            textView.blockControls.setDocumentTitle(documentTitle, refresh: false)

            var didRefreshPresentation = false
            // UIViewControllerRepresentable may update while UIKit handles selection.
            // Unchanged inputs must never even request a storage reconciliation.
            if surfaceChanged || self.presentation != presentation {
                self.surface = surface
                self.presentation = presentation
                didRefreshPresentation = surface.updatePresentation(
                    traits: presentation.traits,
                    labels: presentation.labels)
            }
            if !didRefreshPresentation && (titleProviderFirstSet || titleVersionChanged) {
                surface.refreshAttachmentGeometry()
            }
        }
    }
}

/// Hosts `session.textView` as the single vertical scroll owner with optional header
/// (`EditorDocumentHeader`) in `contentInset.top` and footer (`subpagesSection`) in `contentInset.bottom`.
@MainActor
final class NativeCanvasViewController: UIViewController {
    let textView: NativeTextView
    private var headerHost: UIHostingController<AnyView>?
    private var footerHost: UIHostingController<AnyView>?
    private var onScrollInteraction: (() -> Void)?
    private var didRegisterPanTarget = false
    private var didApplyInitialHeaderOffset = false
    private var measuredWidth: CGFloat?
    private var placeBeforeReflow: NativeTextView.ReadingPlace?
    /// UIKit drops the text's layout for Bold Text before SwiftUI updates this view, and the same
    /// offset then reads as other words: the place is taken when the trait changes.
    private var placeBeforeTraits: NativeTextView.ReadingPlace?
    private var cachedHeaderHeight: CGFloat = 0
    private var cachedFooterHeight: CGFloat = 0
    private var needsHeaderMeasure = false
    private var needsFooterMeasure = false
    private(set) var headerMeasureCount = 0
    private(set) var footerMeasureCount = 0

    init(textView: NativeTextView) {
        self.textView = textView
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        let container = UIView()
        container.backgroundColor = .clear
        textView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(textView)
        // A split view can squeeze the page to nothing while its sidebar slides in. TextKit reads a
        // text container with no width as unlimited and puts text at infinity, which stops the app.
        let trailing = textView.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        trailing.priority = .required - 1
        NSLayoutConstraint.activate([
            textView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            trailing,
            textView.widthAnchor.constraint(greaterThanOrEqualToConstant: 100),
            textView.topAnchor.constraint(equalTo: container.topAnchor),
            textView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        view = container
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        textView.onGeometry = { [weak self] in
            self?.layoutAccessoryViews()
        }
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self, UITraitLegibilityWeight.self]) {
            (controller: NativeCanvasViewController, _) in
            controller.placeBeforeTraits = controller.textView.readingPlace()
            controller.invalidateAccessoryMeasurements()
        }
        if !didRegisterPanTarget {
            didRegisterPanTarget = true
            textView.panGestureRecognizer.addTarget(self, action: #selector(handlePanGesture(_:)))
        }
    }

    func takePlaceBeforeTraits() -> NativeTextView.ReadingPlace? {
        defer { placeBeforeTraits = nil }
        return placeBeforeTraits
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutAccessoryViews()
    }

    override func viewWillLayoutSubviews() {
        super.viewWillLayoutSubviews()
        // A new width (rotation, split view, Stage Manager) reflows the text, and afterwards the
        // same offset points at different words: remember the reader's place before it does.
        if let measuredWidth, measuredWidth != view.bounds.width, !textView.isTracking, !textView.isDecelerating {
            placeBeforeReflow = textView.readingPlace()
        } else if view.bounds.height < textView.bounds.height, textView.isFirstResponder, !textView.isTracking,
            !textView.isDecelerating, let end = textView.selectedTextRange?.end,
            textView.bounds.intersects(textView.caretRect(for: end))
        {
            // The format bar, a picker or a notice took room at the bottom: a caret that was on
            // screen stays there. One the user scrolled away from is left alone.
            placeBeforeReflow = .caret
        }
    }

    func updateAccessories(header: AnyView?, footer: AnyView?, onScrollInteraction: (() -> Void)?) {
        self.onScrollInteraction = onScrollInteraction
        if let header {
            let wrapped = AnyView(
                header
                    .readingColumn()
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: { [weak self] oldHeight, newHeight in
                        guard oldHeight != newHeight else { return }
                        Task { @MainActor [weak self] in self?.invalidateHeaderMeasurement() }
                    }
            )
            if let headerHost {
                headerHost.rootView = wrapped
            } else {
                let host = UIHostingController(rootView: wrapped)
                host.view.backgroundColor = .clear
                addChild(host)
                textView.addSubview(host.view)
                host.didMove(toParent: self)
                headerHost = host
                needsHeaderMeasure = true
            }
            // Every keystroke comes through here; while typing, a change of height reports itself.
            if !textView.isFirstResponder { needsHeaderMeasure = true }
        } else if let headerHost {
            headerHost.willMove(toParent: nil)
            headerHost.view.removeFromSuperview()
            headerHost.removeFromParent()
            self.headerHost = nil
            cachedHeaderHeight = 0
            needsHeaderMeasure = false
        }
        textView.headerAccessoryView = headerHost?.view

        if let footer {
            let wrapped = AnyView(
                footer
                    .readingColumn()
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: { [weak self] oldHeight, newHeight in
                        guard oldHeight != newHeight else { return }
                        Task { @MainActor [weak self] in self?.invalidateFooterMeasurement() }
                    }
            )
            if let footerHost {
                footerHost.rootView = wrapped
            } else {
                let host = UIHostingController(rootView: wrapped)
                host.view.backgroundColor = .clear
                addChild(host)
                textView.addSubview(host.view)
                host.didMove(toParent: self)
                footerHost = host
                needsFooterMeasure = true
            }
            if !textView.isFirstResponder { needsFooterMeasure = true }
        } else if let footerHost {
            footerHost.willMove(toParent: nil)
            footerHost.view.removeFromSuperview()
            footerHost.removeFromParent()
            self.footerHost = nil
            cachedFooterHeight = 0
            needsFooterMeasure = false
        }
        textView.footerAccessoryView = footerHost?.view

        layoutAccessoryViews()
    }

    private func invalidateHeaderMeasurement() {
        needsHeaderMeasure = true
        layoutAccessoryViews()
    }

    private func invalidateFooterMeasurement() {
        needsFooterMeasure = true
        layoutAccessoryViews()
    }

    private func invalidateAccessoryMeasurements() {
        if headerHost != nil { needsHeaderMeasure = true }
        if footerHost != nil { needsFooterMeasure = true }
        layoutAccessoryViews()
    }

    @objc private func handlePanGesture(_ recognizer: UIPanGestureRecognizer) {
        if recognizer.state == .began {
            onScrollInteraction?()
        }
    }

    private func layoutAccessoryViews() {
        let width = textView.bounds.width
        guard view.bounds.width > 0, width > 0 else { return }
        // The Mac centres the text in its reading column; the header and footer centre their own
        // content the same way (`readingColumn()`), so the title and subpages line up with it.
        let side = DocsSpacing.spaceBase + DocsSpacing.readingColumnMargin(width: width)
        if textView.textContainerInset.left != side || textView.textContainerInset.right != side {
            var inset = textView.textContainerInset
            inset.left = side
            inset.right = side
            textView.textContainerInset = inset
        }

        let widthChanged = measuredWidth != width
        if widthChanged {
            measuredWidth = width
        }

        let headerHeight: CGFloat
        if let headerHost {
            if widthChanged || needsHeaderMeasure {
                needsHeaderMeasure = false
                headerMeasureCount += 1
                let fitted = headerHost.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
                cachedHeaderHeight = max(0, ceil(fitted.height))
            }
            headerHeight = cachedHeaderHeight
            let frame = CGRect(x: 0, y: -headerHeight, width: width, height: headerHeight)
            if headerHost.view.frame != frame {
                headerHost.view.frame = frame
            }
        } else {
            cachedHeaderHeight = 0
            needsHeaderMeasure = false
            headerHeight = 0
        }

        let footerHeight: CGFloat
        var hintOverflow: CGFloat = 0
        if let footerHost {
            if widthChanged || needsFooterMeasure {
                needsFooterMeasure = false
                footerMeasureCount += 1
                let fitted = footerHost.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
                cachedFooterHeight = max(0, ceil(fitted.height))
            }
            footerHeight = cachedFooterHeight
            let contentHeight = max(textView.emptyHintBottom, textView.contentSize.height)
            // A wrapped hint can reach below the text: the inset must cover it
            // or the footer's last lines stay unreachable.
            hintOverflow = max(0, textView.emptyHintBottom - textView.contentSize.height)
            let frame = CGRect(x: 0, y: contentHeight, width: width, height: footerHeight)
            if footerHost.view.frame != frame {
                footerHost.view.frame = frame
            }
        } else {
            cachedFooterHeight = 0
            needsFooterMeasure = false
            footerHeight = 0
        }

        let targetInset = UIEdgeInsets(top: headerHeight, left: 0, bottom: footerHeight + hintOverflow, right: 0)
        if textView.contentInset != targetInset {
            let previousAdjustedTop = textView.adjustedContentInset.top
            let wasAtTop =
                abs(textView.contentOffset.y + previousAdjustedTop) <= 1
                || (!didApplyInitialHeaderOffset && abs(textView.contentOffset.y) <= 1)
            textView.contentInset = targetInset
            if headerHeight > 0, !textView.isDragging, !textView.isDecelerating, wasAtTop {
                didApplyInitialHeaderOffset = true
                textView.layoutIfNeeded()
                textView.contentOffset.y = -textView.adjustedContentInset.top
            }
        } else if headerHeight > 0, !didApplyInitialHeaderOffset, !textView.isDragging, !textView.isDecelerating,
            abs(textView.contentOffset.y) <= 1
        {
            didApplyInitialHeaderOffset = true
            textView.contentOffset.y = -textView.adjustedContentInset.top
        }
        if let place = placeBeforeReflow, let surface = textView.blockControls.surface {
            placeBeforeReflow = nil
            textView.restore(place, surface: surface)
        }
    }
}

/// The link editor over a native input: the document's and a column's (PR12a).
extension View {
    func nativeLinkEditing(
        _ target: Binding<NativeLinkTarget?>, input: NativeInputCoordinator?, loc: LocalizationStore,
        onDismiss: @escaping () -> Void = {}
    ) -> some View {
        sheet(
            item: target,
            onDismiss: {
                input?.restoreFocus()
                onDismiss()
            }
        ) { link in
            LinkEditorSheet(
                request: EditorViewModel.LinkEditorRequest(
                    blockID: UUID(),
                    span: link.href.map {
                        InlineLinkSpan(range: link.range, labelRange: link.range, label: link.label, url: $0)
                    },
                    label: link.label, url: link.href ?? "", range: link.range),
                onSave: { label, url in
                    guard input?.applyLink(label: label, url: url, to: link) == true else { return false }
                    target.wrappedValue = nil
                    return true
                },
                onRemove: {
                    input?.removeLink(link)
                    target.wrappedValue = nil
                },
                onCancel: { target.wrappedValue = nil }
            )
            .environment(loc)
        }
    }
}

/// The table editor's subject (PR11a).
struct NativeTableRequest: Identifiable {
    let id: String
}

/// Coordinates async page-link resolution and dismiss-before-push cover gating (PR13c1).
@MainActor
final class NativeDocumentLinkCoordinator {
    private(set) var pendingDocument: Document?
    private var resolveTask: Task<Void, Never>?

    func open(
        documentID linkedID: UUID,
        currentDocumentID: UUID?,
        resolve: (@MainActor (UUID) async -> Document?)?,
        hasPresentedCover: @escaping @MainActor () -> Bool,
        dismissCovers: @escaping @MainActor () -> Void,
        push: @escaping @MainActor (Document) -> Void,
        onFailed: @escaping @MainActor () -> Void = {}
    ) {
        guard
            case .openInApp(let targetID) = documentLinkAction(
                forDocumentID: linkedID, currentDocumentID: currentDocumentID),
            let resolve
        else { return }
        resolveTask?.cancel()
        pendingDocument = nil
        resolveTask = Task { @MainActor [weak self] in
            let document = await resolve(targetID)
            guard let self, !Task.isCancelled else { return }
            guard let document else { return onFailed() }
            if hasPresentedCover() {
                pendingDocument = document
                dismissCovers()
            } else {
                push(document)
            }
        }
    }

    func flushPendingIfReady(
        hasPresentedCover: () -> Bool,
        push: (Document) -> Void
    ) {
        guard !hasPresentedCover(), let document = pendingDocument else { return }
        pendingDocument = nil
        push(document)
    }

    func cancel() {
        resolveTask?.cancel()
        resolveTask = nil
        pendingDocument = nil
    }
}
