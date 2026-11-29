import PhotosUI
import QuickLook
import SwiftUI

struct ClassicEditorView: View {
    @Environment(\.docsTheme) private var theme
    @Bindable var viewModel: EditorViewModel
    let reach: LinkReach
    private let canUpdateLiveDocument: Bool
    let serverHost: String
    /// Origin the reading/editing surfaces gate embedded images against
    /// (`imageLoadPolicy`) — off-origin images are tap-to-load.
    let serverOrigin: String
    var linkRole: LinkRole? = nil
    var initialIsFavorite: Bool = false
    private var offlineOverride: Bool = false
    private var isOffline: Bool { offlineOverride || viewModel.availability.isOffline }
    /// Offline for *status display* only (banner, save status, sync caption): adds the
    /// transport evidence a satisfied-but-dead path produces. Controls keep `isOffline`.
    private var showsOfflineStatus: Bool { offlineOverride || viewModel.availability.showsOfflineStatus }
    /// Display-only debounce of the path/transport offline evidence for the banner, so one slow
    /// request cannot flash it and push the document down and back. Controls, saves and the
    /// sync caption keep their own signals; Work Offline is a choice, so it shows immediately.
    @State private var offlineBannerStatus = DebouncedStatus()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOverEnabled
    private var showsOfflineBanner: Bool {
        offlineOverride || viewModel.availability.isWorkOffline || offlineBannerStatus.value
    }
    var onDeleted: (() -> Void)? = nil
    var onOpenDocument: ((Document) -> Void)? = nil
    var onCreatedDocument: ((Document) -> Void)? = nil

    @Environment(\.scenePhase) private var scenePhase
    @Environment(LocalizationStore.self) private var loc
    @Environment(DocumentCollaborationManager.self) private var collaboration
    @State private var isPresentingShareSheet = false
    @State private var isPresentingOptionsSheet = false
    /// The "In this document" outline sheet. Reached from Options (which hands off through
    /// `pendingOutlineAfterOptions`, as Share does) or Command-F (`outlineFocusesFind`).
    @State private var isPresentingOutline = false
    @State private var pendingOutlineAfterOptions = false
    /// Holds every other presentation back while the outline is on screen — see `OutlinePresentationGate`.
    @State private var outlineGate = OutlinePresentationGate()
    /// A navigation asked for while the outline was on screen — see `navigate(_:)`.
    @State private var outlineHeldNavigation = OutlineHeldNavigation<EditorNavigation>()
    /// An attachment card's QuickLook preview. The cards hand it here (`AttachmentPreviewAction`)
    /// rather than presenting it themselves, so it is held like the rest while the outline is up.
    @State private var attachmentPreviewURL: URL?
    @State private var outlineFocusesFind = false
    /// What the outline sheet last asked the visible canvas to scroll to.
    @State private var outlineScrollRequest: DocumentScrollRequest?
    @State private var conflictToResolve: IdentifiedSyncConflict?
    /// Transient confirmations ("Link copied"). Owned here, not in the sheets
    /// that raise them — those dismiss themselves in the same breath, and a
    /// toast inside one would be torn down before it could be read.
    @State private var toastMessage: ToastMessage?
    @State private var isPresentingPagesTree = false
    /// The struck-through sub-page (or drawer page) the user tapped — see
    /// `pendingDeleteUndoAlert`.
    @State private var documentPendingUndo: Document?
    /// The Subpages row whose Delete swipe action was tapped, awaiting confirmation.
    @State private var subpagePendingDeleteConfirmation: Document?
    /// The drawer row whose Delete was tapped. Deliberately **not** shared with the one above:
    /// each routes to its own view model, so a failure reports on the surface the user is
    /// actually looking at — a drawer deletion reporting through `EditorViewModel` would put
    /// the message on a screen the drawer is covering.
    @State private var drawerPendingDeleteConfirmation: Document?
    /// The row whose Move swipe action was tapped, in the Subpages list or the drawer.
    /// **One** state for both, unlike the two delete confirmations above: the picker reports
    /// its own failures inside itself, so there is no per-surface message to route.
    @State private var documentPendingMove: Document?
    /// Which Subpages row's swipe strip is open. The drawer keeps its **own** state rather
    /// than sharing this one: it floats over this list, and a single value would let either
    /// close the other's strip.
    @State private var subpageSwipe = SwipeRevealState<UUID>()
    /// Where the document body is scrolled to, carried across the reading ↔
    /// editing swap so tapping a block below the fold places a caret instead of
    /// throwing the reader back to the top of the page. Shared by both surfaces
    /// and deliberately not observable — see `EditorScrollAnchorStore`.
    @State private var scrollAnchor = EditorScrollAnchorStore()
    /// Reopens the document where it was last read and offers the way back to the top.
    @State private var readingPosition: ReadingPositionSession
    @State private var readingScrollPosition = ScrollPosition()
    @State private var restoreAnnouncementTask: Task<Void, Never>?
    /// Bumped by a reading-surface layout while a decided restore waits for its row, so the
    /// scroll runs once the rows exist. See `ReadingPositionSession.takeRestoreScroll`.
    @State private var restoreLayoutPass = 0
    @State private var checklistRevealFocusRequest = 0
    /// The pending second phase of each tick made while completed items are hidden — the row
    /// leaving once its tick has landed (see `toggleChecklistFromReading`). Cancelled on untick
    /// and when the screen goes away.
    @State private var checklistSettleTasks: [UUID: Task<Void, Never>] = [:]
    @State private var pagesTreeViewModel: PagesTreeViewModel

    /// Height the formatting bar reserves at the bottom of the editing canvas:
    /// its 44pt tap target plus the inset's own padding.
    private var editingToastInset: CGFloat { DocsSpacing.rowMinHeight + DocsSpacing.spaceBase }
    @State private var pendingShareAfterOptions = false
    @State private var optionsViewModel: OptionsViewModel
    @State private var shareViewModel: ShareViewModel
    @State private var selectedPhotoItem: PhotosPickerItem?
    /// Our claim on this document's live-collaboration session, so the request/release stays
    /// one-shot and balanced even as availability flips. A claim the manager dropped (an
    /// account change) is no longer `holds(_:)` and is re-acquired.
    @State private var collaborationHold: CollaborationSessionHold?
    /// C1's live-write coordinator. `nil` until the first collaboration-session
    /// request, because it needs the `collaboration` manager, which only becomes
    /// available from `@Environment` once the view has been installed — not in
    /// `init`. Built once and retained in `@State` alongside the session hold.
    @State private var liveEditingBridge: LiveEditingBridge?

    init(
        viewModel: EditorViewModel,
        reach: LinkReach,
        serverHost: String,
        serverOrigin: String,
        childrenCache: DocumentChildrenCacheStore = DocumentChildrenCacheStore(),
        linkRole: LinkRole? = nil,
        initialIsFavorite: Bool = false,
        pinRow: Document? = nil,
        isOffline: Bool = false,
        onDeleted: (() -> Void)? = nil,
        onOpenDocument: ((Document) -> Void)? = nil,
        onCreatedDocument: ((Document) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.reach = reach
        // Both navigation surfaces pass the server Document as pinRow. Missing
        // metadata fails closed; linkRole is not an authorization decision.
        self.canUpdateLiveDocument = pinRow?.abilities.update == true
        self.serverHost = serverHost
        self.serverOrigin = serverOrigin
        self.linkRole = linkRole
        self.initialIsFavorite = initialIsFavorite
        self.offlineOverride = isOffline
        _readingPosition = State(
            initialValue: ReadingPositionSession(serverOrigin: serverOrigin, documentID: viewModel.documentID))
        self.onDeleted = onDeleted
        self.onOpenDocument = onOpenDocument
        self.onCreatedDocument = onCreatedDocument
        _optionsViewModel = State(
            initialValue: OptionsViewModel(
                client: viewModel.client, documentID: viewModel.documentID, isFavorite: initialIsFavorite,
                // So Delete can tell a document that exists only here from one the replay has
                // already POSTed, and issue the server DELETE for the latter.
                saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser, pinRow: pinRow))
        _shareViewModel = State(
            initialValue: ShareViewModel(
                client: viewModel.client, documentID: viewModel.documentID, linkReach: reach, linkRole: linkRole))
        // The same store the editor's own Subpages list fills, so a level either
        // side has fetched is available to the other — and so a test can hand
        // both an isolated one.
        _pagesTreeViewModel = State(
            initialValue: PagesTreeViewModel(
                rootID: viewModel.documentID, client: viewModel.client, cache: childrenCache,
                // So "New page" can fall back to a local page when the POST cannot land — and
                // so the drawer's read-time merge scopes local pages to the same account the
                // editor does, rather than to a second store of its own.
                saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser))
    }

    var body: some View {
        // The undo alert is applied here, before the long modifier chain below, purely to
        // keep that chain inside the type-checker's budget — it belongs to the whole screen
        // either way (a struck-through row can be tapped in the Subpages list or the drawer).
        mainContent
            .modifier(outlinePresentation)
            .pendingDeleteUndoAlert(for: heldForOutline($documentPendingUndo)) { document in
                viewModel.undoPendingDelete(document)
            }
            .deleteConfirmationAlert(
                for: heldForOutline($subpagePendingDeleteConfirmation),
                hasLocalSubpages: { viewModel.hasLocalSubpages($0) }
            ) { document in
                Task { await viewModel.deleteSubpage(document) }
            }
            .deleteConfirmationAlert(
                for: heldForOutline($drawerPendingDeleteConfirmation),
                hasLocalSubpages: { viewModel.hasLocalSubpages($0) }
            ) { document in
                Task { await pagesTreeViewModel.deletePage(document) }
            }
            // Keyed to the row it was opened from, with the view model owned in `@State` by
            // `MoveDocumentSheet` — this screen re-renders on nearly every editor state
            // change, and an inline model would be swapped out from under an open picker.
            .sheet(item: heldForOutline($documentPendingMove)) { document in
                MoveDocumentSheet(
                    client: viewModel.client, document: document,
                    saveCoordinator: viewModel.saveCoordinator, signedInUser: viewModel.signedInUser
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .background(theme.colors.surfacePage)
            // While editing, clear the formatting bar the canvas floats at the
            // same edge — Copy Link is reachable from the toolbar mid-edit, so
            // the two genuinely collide.
            .toast($toastMessage, bottomInset: viewModel.isEditing ? editingToastInset : 0)
            // The drawer is an overlay rather than a sheet, so it gets none of a
            // sheet's VoiceOver scoping for free: without this the editor behind
            // it stays in the accessibility tree and a swipe walks straight into
            // toolbar buttons the drawer is covering. Ordered before the presentation,
            // which adds the drawer on top of the hidden content.
            .accessibilityHidden(presentsPagesTree)
            .modifier(pagesDrawerPresentation)
            // One system toolbar in both modes. The document title stays in the
            // canvas as a large content header (`EditorDocumentHeader`) rather than in the
            // bar, so the bar carries only the back button and the trailing actions
            // — hence `.inline` with no `.navigationTitle`.
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                // Leading, beside back: this is a *left* panel, and the trailing
                // group is already three items.
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isPresentingPagesTree = true
                    } label: {
                        ToolbarIcon(.account_tree)
                    }
                    .buttonBorderShape(.circle)
                    .accessibilityLabel(loc[.pages_open])
                    // Hidden here as well as on `mainContent`: toolbar content is
                    // hosted by the navigation bar as its own accessibility
                    // subtree, so hiding the screen's body never reached it, and
                    // a VoiceOver swipe could still land on a bar button the
                    // drawer is covering.
                    .accessibilityHidden(presentsPagesTree)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    toolbarButton(for: viewModel.isEditing ? .done : .edit)
                        .accessibilityHidden(presentsPagesTree)
                }
                ToolbarSpacer(.fixed, placement: .topBarTrailing)
                if editorToolbarActions(
                    isEditing: viewModel.isEditing, isLocal: viewModel.isLocalDocument, isOffline: isOffline
                ).contains(.share) {
                    ToolbarItem(placement: .topBarTrailing) {
                        toolbarButton(for: .share)
                            .accessibilityHidden(presentsPagesTree)
                    }
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    toolbarButton(for: .options)
                        .accessibilityHidden(presentsPagesTree)
                }
            }
            .task(id: viewModel.availability.token) {
                if viewModel.availability.isOffline {
                    viewModel.pauseLoadingWhileOffline()
                    if !viewModel.hasLoadedContent { await viewModel.load() }
                } else {
                    await viewModel.reloadAfterReconnect()
                }
            }
            .onChange(of: viewModel.availability.token) { _, _ in
                if viewModel.availability.isOffline {
                    viewModel.pauseLoadingWhileOffline()
                    isPresentingShareSheet = false
                    pendingShareAfterOptions = false
                }
            }
            // The page turned read-only under an open edit (a re-login whose account is not
            // confirmed yet): end the edit, keeping what was typed for the account it belongs to.
            .onChange(of: viewModel.readOnlyNoteKey) { _, key in
                if key != nil, viewModel.isEditing { viewModel.finishEditing() }
            }
            // Presence: request a live session while this document is on screen, so
            // our avatar shows to peers and theirs to us. Reference-counted + balanced
            // with `release` on disappear; the manager owns the socket lifecycle
            // (linger, suspend, reconnect), so a background/foreground cycle is handled
            // there.
            .onAppear {
                requestCollaborationSessionIfNeeded()
                // Tell the save coordinator a screen is writing under this id. The create
                // replay re-keys a document's draft, coordinator maps and caches from the
                // local id onto the server id — and `EditorViewModel.documentID` is a `let`
                // captured by four sibling view models and by the pushed `NavigationPath`
                // value, so a live screen cannot follow that swap and would keep writing
                // under an id the holds no longer cover. Registering here is what makes the
                // migration defer instead.
                //
                // **For every document, not only locally-created ones.** The motivating case
                // is an ordinary document opened from Home whose id a checkpointed record is
                // about to migrate *onto*: that screen writes under the server id, and the
                // guards protecting it are keyed on the server id too.
                viewModel.noteEditorAppeared()
            }
            // Availability can resolve *after* the editor is already on screen — the
            // `/config/` fetch that decides server support runs concurrently with
            // navigation — so re-request when it flips to available; the one-shot hold
            // keeps this from double-counting.
            .onChange(of: collaboration.availability) { _, _ in
                requestCollaborationSessionIfNeeded()
            }
            // The manager dropped our session (an account change closed it) and bumped this:
            // the claim is gone, so ask again under the account now known.
            .onChange(of: collaboration.sessionsRevision) { _, _ in
                guard let hold = collaborationHold, !collaboration.holds(hold) else { return }
                collaborationHold = nil
                requestCollaborationSessionIfNeeded()
            }
            // The account was confirmed (or changed) under this mounted screen: a session the
            // manager dropped for the handover is asked for again under the account now known.
            .onChange(of: viewModel.signedInUserID) { _, _ in
                // This screen's abilities belong to the account it loaded for; EditorScreen
                // replaces it when another account is named, so it never asks as that account.
                guard !viewModel.loadedSession.isAnotherAccount(than: viewModel.saveCoordinator.signedInSession)
                else { return }
                requestCollaborationSessionIfNeeded()
            }
            // Backstop for the synchronous replica observer: both notifications share
            // one display-frame projection/apply of the latest replica state.
            .onChange(of: collaboration.replicaVersion(for: viewModel.documentID)) { _, _ in
                liveEditingBridge?.replicaDidChange()
            }
            .onChange(of: collaboration.initialSyncVersion(for: viewModel.documentID)) { _, _ in
                liveEditingBridge?.initialSyncDidChange()
            }
            // Live refresh: a peer touched the document (a change signal on the socket
            // bumps this token), so debounce a silent revalidation. Suppressed while the
            // bridge is actively applying live content — the stream is already newer than
            // a REST re-fetch would be, and installing a REST body over it would reset the
            // caret the bridge just preserved.
            .onChange(of: collaboration.remoteChangeToken(for: viewModel.documentID)) { _, _ in
                if liveEditingBridge?.isApplyingLiveContent != true {
                    viewModel.noteRemoteChange()
                }
            }
            .onDisappear {
                // The editor registration is deliberately *not* released here: `onDisappear`
                // means "not visible" (a tab switch, a pushed sub-document), and the replay
                // must not re-key a document whose screen is about to come back. It is
                // released when the view model is deallocated — see `noteEditorAppeared`.
                viewModel.flushPendingChanges()
                liveEditingBridge?.stopRemoteApplies()
                persistReadingPosition()
                // Leaving ends the Back to top offer (it never auto-dismisses under VoiceOver) and
                // drops a restore announcement still waiting for the transition to settle.
                readingPosition.dismissBackToTop()
                readingPosition.cancelPendingRestore()
                restoreAnnouncementTask?.cancel()
                restoreAnnouncementTask = nil
                // A tick still settling hides at once rather than collapsing off screen.
                for task in checklistSettleTasks.values { task.cancel() }
                checklistSettleTasks = [:]
                viewModel.clearChecklistSettling()
                if let hold = collaborationHold {
                    collaboration.release(hold)
                    collaborationHold = nil
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background || phase == .inactive {
                    viewModel.flushPendingChanges()
                    persistReadingPosition()
                }
            }
            .sheet(isPresented: heldForOutline($isPresentingShareSheet)) { shareSheet }
            .sheet(
                isPresented: heldForOutline($isPresentingOptionsSheet),
                onDismiss: {
                    if pendingShareAfterOptions && !isOffline {
                        pendingShareAfterOptions = false
                        isPresentingShareSheet = true
                    } else if pendingOutlineAfterOptions {
                        pendingOutlineAfterOptions = false
                        presentOutline(focusingFind: false)
                    }
                }
            ) {
                optionsSheet
            }
            // `.sheet(item:)`, not `isPresented`: the sheet renders the conflict's server
            // timestamp, so it must never be presented without one. Both choices dismiss
            // the sheet themselves before handing off to the view model.
            .sheet(item: heldForOutline($conflictToResolve)) { conflict in
                ConflictSheetView(
                    conflict: conflict.value,
                    onKeepMine: { viewModel.resolveConflictKeepingMine() },
                    onKeepServer: { Task { await viewModel.resolveConflictKeepingServer() } }
                )
                .presentationDetents([.medium])
                .presentationDragIndicator(.visible)
            }
    }

    /// Extracted from the `.sheet` closure: `body`'s modifier chain is long
    /// enough that inlining these two tips the type-checker over.
    private var shareSheet: some View {
        ShareSheetView(
            viewModel: shareViewModel,
            shareURL: documentShareURL(serverHost: serverHost, documentID: viewModel.documentID),
            onLinkCopied: { toastMessage = ToastMessage(loc[.toast_link_copied]) }
        )
        .presentationDetents([.large])
        .presentationDragIndicator(.visible)
    }

    private var outlinePresentation: DocumentOutlinePresentation {
        DocumentOutlinePresentation(
            isPresented: $isPresentingOutline, focusesFind: outlineFocusesFind,
            documentTitle: viewModel.title,
            // Only what the canvas draws: with completed checklist items hidden, a match inside one
            // would count but could never be scrolled to.
            blocks: viewModel.checklistReadingPresentation.rows.map(\.block),
            findShortcutTitle: loc[.outline_find_placeholder],
            // Not while something else is up: the outline could not present over it.
            findShortcutEnabled: viewModel.hasLoadedContent && !viewModel.isLoading && !hasPendingPresentation,
            closesOutline: outlineGate.closesOutline(hasPendingRequest: hasPendingPresentation),
            onFindShortcut: { presentOutline(focusingFind: true) },
            onScroll: { target in requestOutlineScroll(to: target) },
            onAppear: { outlineGate.outlineAppeared() },
            // Releases whatever was requested while the outline was up; it presents now, and a held
            // navigation runs.
            onDismiss: {
                outlineGate.outlineDismissed()
                if let held = outlineHeldNavigation.takeAfterOutlineDismissed() { perform(held) }
            },
            onSelectHeading: { blockID in
                // Editing: move focus to the heading so restoring the old caret on dismiss cannot
                // scroll the canvas back; `BlockEditorView` scrolls to a newly focused block.
                if viewModel.isEditing { viewModel.focusedBlockID = blockID }
                requestOutlineScroll(to: .block(blockID))
            })
    }

    /// A scroll the outline asked for: a heading, a find match, or the title. The reader chose where
    /// to be, so it also settles "continue reading" — the Back to top offer ends (the outline's jump
    /// is not a programmatic scroll that reports a scroll phase) and a restore still undecided can no
    /// longer pull the page away from the jump. See `ReadingPositionSession.noteDeliberateJump`.
    private func requestOutlineScroll(to target: EditorScrollTarget) {
        readingPosition.noteDeliberateJump(blocks: viewModel.blocks)
        outlineScrollRequest = DocumentScrollRequest.following(outlineScrollRequest, target: target)
    }

    /// Whether anything other than the outline is presented or asking to be.
    private var hasPendingPresentation: Bool {
        isPresentingShareSheet || isPresentingOptionsSheet || isPresentingPagesTree
            || documentPendingMove != nil || subpagePendingDeleteConfirmation != nil
            || drawerPendingDeleteConfirmation != nil || documentPendingUndo != nil || conflictToResolve != nil
            || viewModel.linkEditor != nil || viewModel.isPhotoPickerPresented
            || viewModel.isAttachmentImporterPresented || attachmentPreviewURL != nil
            || outlineHeldNavigation.isHolding
    }

    /// `binding`, held back while the outline is on screen (`OutlinePresentationGate`).
    private func heldForOutline(_ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { outlineGate.releases(binding.wrappedValue) }, set: { binding.wrappedValue = $0 })
    }

    /// `binding`, held back while the outline is on screen (`OutlinePresentationGate`).
    private func heldForOutline<Item>(_ binding: Binding<Item?>) -> Binding<Item?> {
        Binding(get: { outlineGate.release(binding.wrappedValue) }, set: { binding.wrappedValue = $0 })
    }

    /// The Pages drawer, as shown: an overlay rather than a sheet, but held like one so it never
    /// opens underneath the outline.
    private var presentsPagesTree: Bool { outlineGate.releases(isPresentingPagesTree) }

    /// Every navigation away from this document goes through here, so none of them can leave the
    /// outline open over the next document (`OutlineHeldNavigation`). The outline is closed even when
    /// it has not appeared yet, so a sheet still on its way up cannot land on the new document either.
    private func navigate(_ navigation: EditorNavigation) {
        isPresentingOutline = false
        if let now = outlineHeldNavigation.request(navigation, isOutlineOnScreen: outlineGate.isOutlineOnScreen) {
            perform(now)
        }
    }

    private func perform(_ navigation: EditorNavigation) {
        switch navigation {
        case .open(let document): onOpenDocument?(document)
        case .created(let document): onCreatedDocument?(document)
        }
    }

    private func presentOutline(focusingFind: Bool) {
        // The drawer is an overlay, so it can still be open here (Options reached over it). Close it,
        // or the outline would find it pending and close itself straight away (`closesOutline`).
        if isPresentingPagesTree { dismissPagesTree() }
        outlineFocusesFind = focusingFind
        isPresentingOutline = true
    }

    private var optionsSheet: some View {
        OptionsSheetView(
            viewModel: optionsViewModel,
            client: viewModel.client,
            documentID: viewModel.documentID,
            serverHost: serverHost,
            shareURL: documentShareURL(serverHost: serverHost, documentID: viewModel.documentID),
            saveCoordinator: viewModel.saveCoordinator,
            signedInUser: viewModel.signedInUser,
            availability: viewModel.availability,
            onLinkCopied: { toastMessage = ToastMessage(loc[.toast_link_copied]) },
            onShare: { pendingShareAfterOptions = true },
            onOutline: { pendingOutlineAfterOptions = true },
            onDeleted: { queued in
                // A *queued* deletion is still cancellable, so the teardown must not purge:
                // the draft, the create record and the cached body are what the undo puts
                // back. `DocumentSaveCoordinator.completePendingDelete` removes them once the
                // DELETE has really landed. A queued deletion also announces nothing, so this
                // is the only thing that ends the session for it.
                //
                // A *made* deletion deliberately has no branch here any more. It now goes
                // through `completeImmediateDelete`, whose announcement reaches this screen's
                // own `noteDocumentDeleted` → `handleDeletionLanded`, which calls
                // `handleDidDelete()` and additionally goes terminal. Calling it here too
                // would be a harmless second call — it only sets latches and bumps
                // generations — but one reaction path is better than two, and this way the
                // teardown is identical however the deletion was made (from this sheet, or
                // from a swipe on a list while this screen sits in an iPad detail pane).
                if queued {
                    viewModel.handleDidQueueDelete()
                } else {
                    // The announcement has already torn this session down via
                    // `handleDeletionLanded`, which is written for a deletion made *elsewhere*
                    // and so leaves "no longer available" on screen. The user made this one
                    // and is being popped away from it, so drop the message — in this same
                    // turn, before anything renders.
                    viewModel.noteDeletedFromThisScreen()
                }
                onDeleted?()
            }
        )
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    /// The drawer as a panel that follows a finger (`PagesDrawerPresentation`): pulled in from the
    /// leading edge, pushed back out, or sprung open by the toolbar button — which stays the
    /// path that needs no gesture.
    private var pagesDrawerPresentation: some ViewModifier {
        PagesDrawerPresentation(
            isPresented: Binding(get: { presentsPagesTree }, set: { isPresentingPagesTree = $0 }),
            // Not while anything else is up or asking to be, or the pull would open the drawer
            // underneath it.
            isGestureEnabled: !hasPendingPresentation && !isPresentingOutline,
            onPresentedByDrag: { AccessibilityNotification.ScreenChanged().post() }
        ) { progress, pan in
            pagesTreeDrawer(progress: progress, pan: pan)
        }
    }

    private func pagesTreeDrawer(progress: CGFloat, pan: PagesDrawerPanHandlers) -> some View {
        PagesTreeDrawer(
            viewModel: pagesTreeViewModel,
            rootTitle: viewModel.title.isEmpty ? loc[.common_untitled] : viewModel.title,
            onOpen: { document in
                // A page on its way out is not opened from the drawer either.
                guard !viewModel.isDeletePending(document) else {
                    isPresentingPagesTree = false
                    documentPendingUndo = document
                    return
                }
                isPresentingPagesTree = false
                navigate(.open(document))
            },
            onCreated: { document in
                dismissPagesTree()
                navigate(.created(document))
            },
            onClose: { dismissPagesTree() },
            // The drawer closes first: the confirmation is presented by the editor
            // beneath it, and leaving the drawer up would put a system alert over a
            // transitioning overlay.
            onRequestDelete: { document in
                dismissPagesTree()
                drawerPendingDeleteConfirmation = document
            },
            // Same handover as Delete, and for the same reason: the drawer closes and
            // the editor beneath it presents the picker.
            onRequestMove: { document in
                dismissPagesTree()
                documentPendingMove = document
            },
            onUndoPendingDelete: { document in
                dismissPagesTree()
                documentPendingUndo = document
            },
            progress: progress,
            pan: pan
        )
        .task {
            // Nothing announces an overlay the way it would a sheet, so say the screen
            // changed and let VoiceOver land in the drawer. Only when it is open: a drag
            // mounts the drawer before it is known to be staying, and announces on release.
            if presentsPagesTree { AccessibilityNotification.ScreenChanged().post() }
            // A document queued for deletion is asked nothing — the same rule
            // `load`/`revalidate`/`refresh` follow, and this is the one other path
            // that would GET its children.
            guard !viewModel.isDocumentPendingDelete else { return }
            await pagesTreeViewModel.loadRoot()
        }
    }

    private func dismissPagesTree() {
        isPresentingPagesTree = false
        AccessibilityNotification.ScreenChanged().post()
    }

    /// The banner stack above the document. The animations live on this container, not on
    /// `mainContent`, so a banner coming or going animates without also animating the
    /// loading/reading/editing content swap in the same transaction.
    private var bannerStack: some View {
        EditorBannerStack(
            showsOfflineBanner: showsOfflineBanner,
            hasLocalCopy: viewModel.hasLocalCopy,
            limitedNativeOfflineRead: viewModel.isNativeLimitedOfflineRead
                || (offlineOverride && viewModel.isNativeBaselineRequiredOffline),
            hasConflict: viewModel.syncConflict != nil,
            showUpdateAvailable: viewModel.updateAvailable && !viewModel.isEditing,
            isDocumentPendingDelete: viewModel.isDocumentPendingDelete,
            readOnlyNote: viewModel.hasLoadedContent ? viewModel.readOnlyNoteKey.map { loc[$0] } : nil,
            errorKey: viewModel.errorKey,
            errorDetail: viewModel.errorDetail,
            onTapConflict: {
                viewModel.dismissFocusForSheet()
                conflictToResolve = viewModel.syncConflict.map(IdentifiedSyncConflict.init)
            },
            onApplyPendingUpdate: { viewModel.applyPendingUpdate() },
            onUndoPendingDelete: {
                viewModel.undoPendingDeleteForThisDocument()
                Task { await viewModel.load() }
            })
    }

    /// The screen's content column, lifted out of `body` so the long
    /// modifier chain that follows stays type-checkable on its own — with
    /// both in one expression the compiler gives up.
    private var mainContent: some View {
        VStack(spacing: 0) {

            bannerStack

            if viewModel.isLoading {
                EditorLoadingPlaceholder()
            } else if viewModel.needsOnlineContent {
                ContentUnavailableView {
                    Label {
                        Text(loc[.editor_offline_unavailable_title])
                    } icon: {
                        MaterialSymbol(.wifi_off, size: 44)
                    }
                } description: {
                    Text(loc[.editor_offline_open_online])
                } actions: {
                    if !viewModel.availability.isOffline {
                        DocsButton(title: loc[.common_retry], variant: .secondary) {
                            Task { await viewModel.reloadAfterReconnect() }
                        }
                    }
                }
            } else if viewModel.isEditing {
                editingSurface
            } else {
                readingSurface
            }
        }
        .onChange(of: viewModel.availability.transportOfflineEvidence, initial: true) { _, raw in
            offlineBannerStatus.update(raw)
        }
        // The column fills the screen in every state, so `body`'s page background does
        // too. Without it a branch with no greedy child (the loading spinner) leaves the
        // `VStack` only as wide as that child, and the page colour paints a narrow strip
        // down the middle with the system background either side — invisible on White,
        // obvious on Paper.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        // Attachment cards in either canvas hand their preview here instead of presenting it
        // themselves, so it is held while the outline is up like every other presentation.
        .environment(\.attachmentPreview, AttachmentPreviewAction { attachmentPreviewURL = $0 })
        .quickLookPreview(heldForOutline($attachmentPreviewURL))
    }

    // MARK: - Editing

    private var editingSurface: some View {
        BlockEditorView(
            viewModel: viewModel, serverOrigin: serverOrigin, isOffline: isOffline, scrollAnchor: scrollAnchor,
            scrollRequest: outlineScrollRequest
        ) {
            // The same header the reading surface draws, so the swap moves
            // nothing. Only the status slot differs: `saveStatusDisplay` decides
            // what it says — including holding back any claim of a sync while a
            // conflict parks the push, which is the rule that row exists to
            // honour — and falls back to the reading caption when it has
            // nothing of its own to add (`.none`), so the slot is never empty
            // and its height never changes under the user mid-keystroke.
            EditorDocumentHeader(
                title: viewModel.title, onEditTitle: { viewModel.updateTitle($0) }, reach: reach,
                peers: headerPeers, onConsumeInitialTitleFocus: viewModel.consumeInitialTitleFocus,
                onTitleFocusChange: { viewModel.isTitleFocused = $0 }
            ) {
                editingStatus
            }
        }
        .safeAreaInset(edge: .bottom) {
            // A container so the glass surfaces stacked here (the bar, and the
            // slash menu or `[[` page picker when one is up) are rendered as one
            // system pass and blend where they meet, rather than as separate
            // panes sitting on top of each other.
            GlassEffectContainer(spacing: DocsSpacing.spaceXS) {
                VStack(spacing: DocsSpacing.spaceXS) {
                    if viewModel.isUploadingPhoto {
                        uploadingBanner(loc[.editor_uploading_photo], a11y: loc[.editor_uploading_photo_a11y])
                    }
                    if viewModel.isUploadingAttachment {
                        uploadingBanner(loc[.editor_uploading_file], a11y: loc[.editor_uploading_file_a11y])
                    }
                    if let query = viewModel.slashQueryText {
                        SlashMenuView(
                            query: query, isOffline: isOffline,
                            isLocalDocument: viewModel.isLocalDocument,
                            onSelect: { viewModel.applySlashSelection($0) })
                    }
                    // "Link a page", opened by typing `[[`. Never up together with the
                    // slash menu: `pageLinkPicker` is nil while a slash query is open.
                    PageLinkPickerHost(viewModel: viewModel)
                    EditorFormattingBar(viewModel: viewModel, isOffline: isOffline)
                }
            }
            .padding(.horizontal, DocsSpacing.gutter)
            .padding(.bottom, DocsSpacing.spaceXS)
        }
        // The out-of-process system picker: no photo-library usage description and
        // no project.yml change are needed. Do NOT add `photoLibrary: .shared()` —
        // that makes it in-process and would require NSPhotoLibraryUsageDescription.
        .photosPicker(
            isPresented: heldForOutline($viewModel.isPhotoPickerPresented), selection: $selectedPhotoItem,
            matching: .images
        )
        // The system document picker, also out of process: no usage description
        // and no project.yml change. `.item` because the server decides what it
        // will accept — the app has no business second-guessing which types a
        // deployment allows.
        .fileImporter(
            isPresented: heldForOutline($viewModel.isAttachmentImporterPresented),
            allowedContentTypes: [.item]
        ) { result in
            // A cancelled pick is `.failure(CocoaError.userCancelled)`; either
            // way there is nothing to insert and nothing to report.
            guard case .success(let url) = result else { return }
            Task { await viewModel.insertAttachment(loadingFile: { try loadPickedAttachmentFile(at: url) }) }
        }
        .onChange(of: selectedPhotoItem) { _, newItem in
            guard let newItem else { return }
            // Clear immediately so re-picking the same asset fires onChange again.
            selectedPhotoItem = nil
            Task {
                await viewModel.insertPhoto(
                    isOffline: isOffline,
                    loadingData: { try await newItem.loadTransferable(type: Data.self) })
            }
        }
        // `.sheet(item:)` rather than `isPresented`: the request carries the
        // block, span and range the edit applies to, and a fresh `id` per
        // presentation reseeds the fields.
        .sheet(item: heldForOutline($viewModel.linkEditor)) { request in
            LinkEditorSheet(
                request: request,
                onSave: { label, url in viewModel.commitLinkEditing(label: label, url: url) },
                onRemove: request.span.map { span in
                    {
                        viewModel.cancelLinkEditing()
                        viewModel.removeLink(blockID: request.blockID, span: span)
                    }
                },
                onCancel: { viewModel.cancelLinkEditing() }
            )
        }
    }

    /// The editing session's save status, in the document header's status slot.
    ///
    /// It used to be a strip pinned *above* the canvas, which cost two jumps:
    /// the reading header's own metadata row had no counterpart while editing,
    /// and the strip appeared out of nothing on the first keystroke
    /// (`saveStatusDisplay` is `.none` while `.idle`) and shoved the whole
    /// document down ~52pt under the caret. Sharing the header's slot fixes
    /// both, and `saveStatusDisplay`'s precedence — including holding back any
    /// claim of a sync while a conflict parks the push — is untouched.
    ///
    /// `.none` falls through to the reading caption rather than collapsing, so
    /// the slot always says *something* and can never change height mid-edit.
    /// The trade this makes: the status now scrolls with the document instead of
    /// staying pinned. Nothing is lost that the user cannot reach — the toolbar
    /// keeps Done, which flushes exactly as tapping "Save" here does.
    @ViewBuilder
    private var editingStatus: some View {
        let display = saveStatusDisplay(
            saveState: viewModel.saveState,
            hasConflict: viewModel.syncConflict != nil,
            hasUnsavedLocalContent: viewModel.hasUnsavedLocalContent,
            connectionDown: offlineOverride || viewModel.availability.connectionAppearsDown)
        if display == .none {
            syncCaptionLabel
        } else {
            SaveStatusIndicator(
                display: display, failureDetail: viewModel.saveFailureDetail,
                failureOffersRetry: viewModel.saveFailureOffersRetry, onTap: { viewModel.saveNow() })
        }
    }

    /// The reading surface's status slot: the live "Synced 5 minutes ago" /
    /// "Couldn't save · tap to retry" caption.
    ///
    /// Extracted from `headerBlock` when the header became shared, so the two
    /// surfaces' slots are literally the same view where they say the same
    /// thing.
    private var syncCaptionLabel: some View {
        EditorSyncCaptionLabel(
            hasUnsavedLocalContent: viewModel.hasUnsavedLocalContent,
            hasConflict: viewModel.syncConflict != nil,
            showsOfflineStatus: showsOfflineStatus,
            controlsOffline: isOffline,
            saveState: viewModel.saveState,
            lastSyncedAt: viewModel.lastSyncedAt,
            onRetry: { viewModel.saveNow() })
    }

    private func uploadingBanner(_ message: String, a11y: String) -> some View {
        HStack(spacing: DocsSpacing.spaceXS) {
            ProgressView()
            Text(message)
                .font(DocsFont.footnote)
                .foregroundStyle(theme.colors.textSecondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, DocsSpacing.spaceSM)
        .padding(.vertical, DocsSpacing.spaceXS)
        // Glass like its siblings: this floats in the same container, directly
        // above the formatting bar, so a flat capsule here would read as a
        // material seam on the one surface stack the app renders as glass.
        .glassEffect(.regular, in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(a11y)
    }

    // MARK: - Reading

    /// The queued-photo state for a block, or nil when it is not a placeholder image.
    private func pendingAttachmentDisplay(for block: EditorBlock) -> PendingAttachmentDisplay? {
        guard case .image(_, let url) = block.kind else { return nil }
        return viewModel.pendingAttachmentDisplay(forPlaceholderURL: url)
    }

    private func pendingAttachmentAlt(for block: EditorBlock) -> String {
        guard case .image(let alt, _) = block.kind else { return "" }
        return alt
    }

    private func retryPendingAttachment(for block: EditorBlock) {
        guard case .image(_, let url) = block.kind else { return }
        viewModel.retryPendingAttachment(placeholderURL: url)
    }

    /// The reading half of the editor.
    ///
    /// Laid out to match `BlockEditorView` block for block: the same header, the
    /// same `EditorBlockMetrics.gutter`, the same `blockSpacing` between rows,
    /// and the same header-to-body gap — so the tap that swaps this for the
    /// editing canvas moves nothing.
    ///
    /// A flat stack rather than nested section stacks: the two canvases have to
    /// contribute the same gaps in the same order for the scroll offset to mean
    /// the same thing in both.
    private var readingSurface: some View {
        let presentation = viewModel.checklistReadingPresentation
        let numbering = numberedIndices(in: viewModel.blocks)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: EditorBlockMetrics.blockSpacing) {
                    readingHeader
                        // Tops the stack's own `blockSpacing` up to the header-to-body
                        // gap, exactly as the editing canvas does.
                        .padding(.bottom, EditorBlockMetrics.headerToBodySpacing - EditorBlockMetrics.blockSpacing)

                    if presentation.hasChecklistItems {
                        ChecklistReadingControls(
                            hidesCompleted: Binding(
                                get: { viewModel.hidesCompletedChecklistItems },
                                set: { viewModel.setHidesCompletedChecklistItems($0) }),
                            hiddenCount: presentation.hiddenCount,
                            revealFocusRequest: checklistRevealFocusRequest)
                    }

                    if viewModel.blocks.isEmpty {
                        // `isDocumentPendingDelete` joins the error check for the same reason the
                        // error is here at all: the gated load leaves `blocks` empty *and* — since the
                        // notice is rendered from the predicate rather than an `errorKey` — no error to
                        // suppress this. Without it the screen claims a document with content is empty
                        // and offers "Start writing", which `canStartEditing` makes a silent no-op.
                        if viewModel.hasLoadedContent, viewModel.errorKey == nil, !viewModel.isDocumentPendingDelete {
                            emptyContent
                        }
                    } else {
                        ForEach(presentation.rows) { row in
                            let index = row.sourceIndex
                            let block = row.block
                            Group {
                                // A queued photo renders from the bytes on disk. Branched here
                                // rather than inside `MarkdownBlockView` because the state and the
                                // Retry/Remove intents belong to the view model, which that view
                                // deliberately does not take — and ahead of `MarkdownImageView`,
                                // whose fail-closed policy would otherwise show a tap-to-load card
                                // for a URL that can never be fetched.
                                if let display = pendingAttachmentDisplay(for: block) {
                                    PendingAttachmentImageView(
                                        alt: pendingAttachmentAlt(for: block), display: display,
                                        onRetry: { retryPendingAttachment(for: block) },
                                        onRemove: { viewModel.removePendingAttachment(blockID: block.id) }
                                    )
                                    // Inset by its nesting, as `MarkdownBlockView`'s image arm is.
                                    .padding(.leading, EditorBlockMetrics.listIndentInset(block.indent))
                                } else if case .checklistItem = block.kind {
                                    MarkdownBlockView(
                                        block: block, serverOrigin: serverOrigin,
                                        numberedIndex: numbering[index],
                                        isOffline: isOffline,
                                        onToggleChecklist: viewModel.readOnlyNoteKey == nil
                                            ? { toggleChecklistFromReading(block.id) } : nil,
                                        onTapText: {
                                            snapshotScrollForModeSwap()
                                            viewModel.startEditing(focusing: block.id)
                                        }
                                    )
                                } else {
                                    MarkdownBlockView(
                                        block: block, serverOrigin: serverOrigin,
                                        numberedIndex: numbering[index],
                                        isOffline: isOffline
                                    )
                                    .contentShape(Rectangle())
                                    .onTapGesture {
                                        // Snapshot before the swap, not during it:
                                        // the outgoing ScrollView's last geometry
                                        // report is zero.
                                        snapshotScrollForModeSwap()
                                        viewModel.startEditing(focusing: block.id)
                                    }
                                }
                            }
                            .id(EditorScrollTarget.block(block.id))
                            .recordingEditorBlockFrame(block.id)
                            // Plays only inside a settled tick's collapse (`toggleChecklistFromReading`);
                            // everywhere else a row appearing or going (a remote edit, the Hide
                            // completed switch) is unchanged.
                            .transition(DocsMotion.checklistCollapseTransition(reduceMotion: reduceMotion))
                        }
                    }

                    subpagesSection
                        .padding(.top, EditorBlockMetrics.headerToBodySpacing - EditorBlockMetrics.blockSpacing)
                }
                .padding(.horizontal, EditorBlockMetrics.gutter)
                .padding(.top, DocsSpacing.spaceSM)
                .padding(.bottom, DocsSpacing.spaceLG)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollPosition($readingScrollPosition)
            // Recorded continuously, read once — when the editing canvas appears
            // and asks where the reader was.
            //
            // The `+ contentInsets.top` normalizes to "distance scrolled from the
            // content's own top edge", which is the origin `scrollTo(y:)` uses,
            // whereas `contentOffset.y` is measured from the scroll view's bounds.
            // **Measured as zero for these two scroll views**, so it changes nothing
            // today and is kept only because the un-normalized form is wrong the
            // moment either surface gains a top inset. It is *not* what fixed the
            // ~110pt error the handoff first showed — that was the editing canvas's
            // `LazyVStack` clamping the restore, and adding this term made no
            // difference to it whatsoever.
            .onScrollGeometryChange(for: CGFloat.self) {
                $0.contentOffset.y + $0.contentInsets.top
            } action: { _, offset in
                scrollAnchor.noteScrolled(to: offset)
            }
            .onPreferenceChange(EditorBlockFramesKey.self) { frames in
                scrollAnchor.noteBlockFrames(frames)
                if readingPosition.hasPendingRestoreScroll { restoreLayoutPass &+= 1 }
            }
            .onAppear {
                if let blockID = scrollAnchor.consumePendingBlock() {
                    if presentation.rows.contains(where: { $0.id == blockID }) {
                        proxy.scrollTo(EditorScrollTarget.block(blockID), anchor: .top)
                    } else {
                        readingScrollPosition.scrollTo(y: 0)
                    }
                } else if let offsetY = scrollAnchor.consumePendingOffset() {
                    readingScrollPosition.scrollTo(y: offsetY)
                } else {
                    restoreReadingPosition(proxy)
                }
            }
            // Content that arrives after the surface appeared. This is the **cached** open, not
            // the rare one: `load()` installs the cached body from `.task`, after this surface
            // has appeared over an empty page (only a network fetch shows the loading
            // placeholder, and so brings a new surface that restores from `onAppear`).
            .onChange(of: viewModel.hasLoadedContent) { _, _ in restoreReadingPosition(proxy) }
            // The rows that content inserted have now been laid out; scroll to the decided block.
            .onChange(of: restoreLayoutPass) { _, _ in scrollToPendingRestore(proxy) }
            // Flipping "Hide completed" changes which rows exist; a restore still pending was
            // decided against the old set and must not land on the new one later.
            .onChange(of: viewModel.hidesCompletedChecklistItems) { _, _ in
                readingPosition.cancelPendingRestore()
            }
            .onChange(of: outlineScrollRequest) { _, request in
                guard let request else { return }
                // The reading header carries no scroll id; the top is offset zero.
                if request.target == .header {
                    readingScrollPosition.scrollTo(y: 0)
                } else {
                    proxy.scrollTo(request.target, anchor: .top)
                }
            }
            .refreshable {
                await viewModel.refresh()
            }
            // The Subpages rows live in this scroll view, so an open swipe strip closes here for
            // the same reason it does on Home and in the drawer — and guarded the same way, so a
            // swipe that nudges this scroll view does not close its own strip.
            .onScrollPhaseChange { _, phase in
                // Any movement ends the offer, including the programmatic and VoiceOver scrolls
                // that never report `.interacting`.
                if phase != .idle { readingPosition.dismissBackToTop() }
                if phase == .interacting {
                    // The reader took hold of the page before a restore landed; leave it with them.
                    readingPosition.cancelPendingRestore()
                    subpageSwipe = swipeRevealAfterScrollInteraction(subpageSwipe)
                }
            }
            // A `.link` run in a `Text` — an inline markdown link, or a bare URL the
            // autolinker matched — dispatches through this action. Without an override the
            // default one hands every link to the system, so a link to a sub-page left the app
            // for Safari. Scoped to the reading surface: it is the only subtree that renders
            // content the user didn't type, and the sheets keep the system behavior.
            .environment(\.openURL, OpenURLAction(handler: openLink))
            .overlay(alignment: .bottom) { backToTopOffer }
            // Keeps "Back to top" reachable from the VoiceOver actions rotor on the reading surface.
            .accessibilityActions {
                if readingPosition.offersBackToTop {
                    Button(loc[.editor_back_to_top]) { backToTop() }
                }
            }
        }
    }

    // MARK: - Continue reading

    /// Decides the restore once the content is here, and scrolls at once if its rows are already
    /// laid out (the surface appeared with its content). Otherwise — content that has only just
    /// been inserted, as a cached open's is — the next layout's frames report runs the scroll
    /// (`restoreLayoutPass`).
    private func restoreReadingPosition(_ proxy: ScrollViewProxy) {
        guard
            readingPosition.beginRestore(
                blocks: viewModel.blocks, userHasScrolled: scrollAnchor.currentOffsetY > 8) != nil
        else { return }
        scrollToPendingRestore(proxy)
    }

    /// Scrolls to the block the reader left off at, once its row is laid out. Not animated:
    /// it is the page opening, not a gesture, and it must not fight the layout still settling.
    private func scrollToPendingRestore(_ proxy: ScrollViewProxy) {
        guard
            let blockID = readingPosition.takeRestoreScroll(
                presentedBlockIDs: Set(viewModel.checklistReadingPresentation.rows.map(\.id)),
                laidOutBlockIDs: scrollAnchor.laidOutBlockIDs, voiceOverEnabled: voiceOverEnabled)
        else { return }
        proxy.scrollTo(EditorScrollTarget.block(blockID), anchor: .top)
        // The jump is silent for VoiceOver users otherwise, like the Toast announcement.
        // Posted after the push transition settles, otherwise the screen change speech cuts it off.
        let message = loc[.editor_continued_reading]
        restoreAnnouncementTask?.cancel()
        restoreAnnouncementTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(600))
            guard !Task.isCancelled else { return }
            AccessibilityNotification.Announcement(message).post()
        }
    }

    private func backToTop() {
        readingPosition.dismissBackToTop()
        if reduceMotion {
            readingScrollPosition.scrollTo(y: 0)
        } else {
            withAnimation(.snappy) { readingScrollPosition.scrollTo(y: 0) }
        }
    }

    private func persistReadingPosition() {
        readingPosition.persist(blocks: viewModel.blocks, topVisibleBlockID: scrollAnchor.lastTopVisibleBlockID)
    }

    /// Respects Reduce Motion: the pill appears and goes without animating, and the scroll back
    /// is instant.
    private var backToTopOffer: some View {
        ZStack {
            if readingPosition.offersBackToTop {
                BackToTopPill(title: loc[.editor_back_to_top], accessibilityLabel: loc[.editor_back_to_top_a11y]) {
                    backToTop()
                }
                .padding(.bottom, DocsSpacing.spaceBase)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
        .animation(reduceMotion ? nil : .snappy, value: readingPosition.offersBackToTop)
    }

    /// A checkbox tapped on the reading surface.
    ///
    /// With completed items hidden, a tick is two phases, so the row is seen ticked before it
    /// goes: first the tick alone (the row stays, checked, while its checkbox pulses), then —
    /// after `DocsMotion.checklistSettleDelay` — the row leaves inside the collapse animation
    /// (a fade under Reduce Motion, after a shorter beat) and the rows below close up. An
    /// untick during the beat cancels the second phase and the row stays.
    private func toggleChecklistFromReading(_ blockID: UUID) {
        guard viewModel.hidesCompletedChecklistItems else {
            viewModel.toggleChecklist(blockID: blockID)
            return
        }
        checklistSettleTasks[blockID]?.cancel()
        checklistSettleTasks[blockID] = nil
        guard let token = viewModel.toggleChecklistSettling(blockID: blockID) else { return }
        let delay = DocsMotion.checklistSettleDelay(reduceMotion: reduceMotion)
        let collapse = DocsMotion.checklistCollapseAnimation(reduceMotion: reduceMotion)
        checklistSettleTasks[blockID] = Task { @MainActor in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            checklistSettleTasks[blockID] = nil
            let hid = withAnimation(collapse) {
                viewModel.finishChecklistSettling(blockID: blockID, token: token)
            }
            // The row may have held VoiceOver focus; give it the reveal control to land on.
            if hid { checklistRevealFocusRequest += 1 }
        }
    }

    /// Raw offsets still preserve the ordinary parity handoff. With checklist
    /// chrome or hidden rows, measured block identity preserves the logical place.
    private func snapshotScrollForModeSwap() {
        // The reading surface is about to be replaced; the offer and a restore not yet
        // scrolled to belong to it.
        readingPosition.dismissBackToTop()
        readingPosition.cancelPendingRestore()
        guard viewModel.checklistReadingPresentation.hasChecklistItems || viewModel.hidesCompletedChecklistItems else {
            scrollAnchor.snapshotForSwap()
            return
        }
        let allIDs = viewModel.blocks.map(\.id)
        let readingIDs = ChecklistReadingPresentation(
            blocks: viewModel.blocks, hidingCompleted: viewModel.hidesCompletedChecklistItems,
            settling: viewModel.checklistSettling.ids
        ).rows.map(\.id)
        scrollAnchor.snapshotForSwap(
            blockOrder: viewModel.isEditing ? allIDs : readingIDs,
            restoringAmong: viewModel.isEditing ? readingIDs : allIDs)
    }

    private func openLink(_ url: URL) -> OpenURLAction.Result {
        switch documentLinkAction(for: url, serverHost: serverHost, currentDocumentID: viewModel.documentID) {
        case .openInBrowser:
            return .systemAction
        case .alreadyOpen:
            return .handled
        case .openInApp(let linkedID):
            // No navigation host (previews, and nothing else today): the link is still a
            // real URL, so let the system have it rather than swallow the tap.
            guard onOpenDocument != nil else { return .systemAction }
            Task {
                if let document = await viewModel.openLinkedDocument(linkedID) {
                    navigate(.open(document))
                }
            }
            return .handled
        }
    }

    private var emptyContent: some View {
        ContentUnavailableView {
            Label {
                Text(loc[.editor_empty_title])
            } icon: {
                MaterialSymbol(.description, size: 20)
            }
        } description: {
            Text(loc[.editor_empty_body])
        } actions: {
            // Offline included: a cached-empty document is a legitimate edit target,
            // and the first keystroke's draft is written before any network attempt.
            Button(loc[.editor_start_writing]) {
                viewModel.startEditing()
            }
            .font(DocsFont.body)
            .foregroundStyle(viewModel.canStartEditing ? theme.colors.textBrand : theme.colors.textTertiary)
            .disabled(!viewModel.canStartEditing)
        }
        .padding(.top, DocsSpacing.spaceLG)
    }

    /// Peers present in this document, read through the manager so the value
    /// tracks both a peer joining/leaving and the manager swapping in a fresh
    /// session — the view never caches a stale session reference. `[]` (bar
    /// hidden) whenever live collaboration is unavailable or nobody else is here.
    private var collaborationPeers: [CollaborationPeer] {
        collaboration.peers(for: viewModel.documentID)
    }

    /// Opens a live-collaboration session once, if we don't already hold one and
    /// live editing is available. A no-op when unavailable (`acquireSession(for:)`
    /// returns nil), so it can be retried when availability later flips.
    ///
    /// Also builds the C1 bridge on first call — lazily, because it needs the
    /// `collaboration` manager from `@Environment`, which isn't available in
    /// `init`. Built regardless of whether a session actually opens this call
    /// (retrying availability later must not mint a second bridge instance and
    /// lose the first's identity map / seed state).
    private func requestCollaborationSessionIfNeeded() {
        // First, before the bridge is even built: a document the server has never seen has no
        // collaboration room to join — the socket dials a URL containing its id. A document
        // queued for deletion is the same shape for a different reason: it is on its way out,
        // and "no requests for a tombstoned document" has to include the socket.
        guard !viewModel.isLocalDocument, !viewModel.isDocumentPendingDelete,
            !viewModel.saveCoordinator.isNativeOwned(documentID: viewModel.documentID),
            !viewModel.saveCoordinator.hasCheckpointedCreate(forServerID: viewModel.documentID)
        else { return }
        if liveEditingBridge == nil {
            let bridge = LiveEditingBridge(
                documentID: viewModel.documentID, viewModel: viewModel, collaboration: collaboration,
                serverOrigin: "https://\(serverHost)")
            liveEditingBridge = bridge
            // Thread the outbound write path in (C2c). Weak on the VM side, so no cycle.
            // The gate inside `forwardLocalEdit` keeps this a no-op until live-write mode
            // is actually engaged, so classic-only documents are unaffected.
            viewModel.liveWrite = bridge
        }
        guard collaborationHold == nil else { return }
        if let hold = collaboration.acquireSession(
            for: viewModel.documentID, canUpdate: canUpdateLiveDocument)
        {
            collaborationHold = hold
            // Register the bridge's synchronous read-apply observer on every session
            // (re)acquisition, NOT once at bridge construction. The manager drops it when
            // this document's entry is torn down after linger, but the bridge (held in
            // `@State`) outlives that, so a reopen must re-register or the C2c stale-baseline
            // race reopens. Keying it to acquisition also means a document that never opens a
            // session (feature off / unsupported / offline) never registers one — no leak.
            liveEditingBridge?.registerReplicaObserver()
        }
    }

    /// The reading canvas's document header: the title as a large content
    /// header (moved out of the nav bar to match the handoff — the bar keeps
    /// only the back button and trailing actions), then the reach pill and the
    /// sync caption on the row beneath it.
    ///
    /// The *same* `EditorDocumentHeader` the editing canvas draws — only the
    /// status slot and the title's editability differ — so the swap between the
    /// two surfaces moves nothing.
    private var readingHeader: some View {
        EditorDocumentHeader(
            title: viewModel.title, onEditTitle: nil, reach: reach, peers: headerPeers
        ) {
            syncCaptionLabel
        }
    }

    private var subpagesSection: some View {
        EditorSubpagesSection(
            viewModel: viewModel,
            subpageSwipe: $subpageSwipe,
            documentPendingUndo: $documentPendingUndo,
            subpagePendingDeleteConfirmation: $subpagePendingDeleteConfirmation,
            documentPendingMove: $documentPendingMove,
            onNavigate: navigate)
    }

    /// Template images let the native toolbar recognize icon-only actions and
    /// keep their glass surfaces circular. Each button states its own label: the glyph is a
    /// Private-Use-Area character with no spoken text.
    @ViewBuilder
    private func toolbarButton(for action: EditorToolbarAction) -> some View {
        switch action {
        case .edit:
            Button {
                snapshotScrollForModeSwap()
                viewModel.startEditing()
            } label: {
                ToolbarIcon(.edit)
            }
            // `startEditing` silently declines without loaded content, and offline with
            // nothing cached that is now the common case — where the load error also
            // suppresses "Start writing", leaving Edit as the only affordance on screen
            // doing nothing at all. Mirror the formatting bar's rule: if the view model
            // would decline, don't invite the tap. `canStartEditing` is the very predicate
            // the guard uses, so the two cannot drift; it is keyed to loaded content, not
            // to connectivity — the parameter this resolver dropped.
            .disabled(!viewModel.canStartEditing)
            .buttonBorderShape(.circle)
            .accessibilityLabel(loc[.editor_action_edit])

        case .done:
            Button {
                snapshotScrollForModeSwap()
                viewModel.finishEditing()
            } label: {
                ToolbarIcon(.check, filled: true)
            }
            .buttonBorderShape(.circle)
            .accessibilityLabel(loc[.editor_action_done])

        case .share:
            Button {
                guard !isOffline else { return }
                isPresentingShareSheet = true
            } label: {
                ToolbarIcon(.share)
            }
            .buttonBorderShape(.circle)
            .accessibilityLabel(loc[.editor_action_share])

        case .options:
            Button {
                isPresentingOptionsSheet = true
            } label: {
                ToolbarIcon(.more_horiz)
            }
            .buttonBorderShape(.circle)
            .accessibilityLabel(loc[.editor_action_options])
        }
    }

    /// The peers the shared header's `PresenceBar` draws.
    ///
    /// The Options button used to carry a presence *count badge* while editing,
    /// because the reading surface's avatar stack had no editing counterpart —
    /// "the same information, in the space a toolbar has". The document header is
    /// shared now and draws `PresenceBar` in both modes, so that badge became a
    /// second copy of the same fact one row above it, and it is gone. Presence
    /// has one home again, and `presentedPeerCount` — with its tests — becomes
    /// the one rule for whether peer state is fresh enough to show at all,
    /// applied on **both** surfaces. Before, only the badge honoured it: the
    /// reading surface drew its avatars offline, where they are whatever the
    /// socket last said.
    private var headerPeers: [CollaborationPeer] {
        presentedPeerCount(peerCount: collaborationPeers.count, isOffline: isOffline) == nil
            ? [] : collaborationPeers
    }
}
