import Foundation
import os

/// Whether a recorded failure could be the body read's own, as opposed to the sub-page list
/// read that `revalidate`/`refresh` issue alongside it. Both run concurrently, so the list's
/// failure (the same 404/403, usually) can be recorded first, and the error detail must quote
/// the request whose failure the catch is handling.
func isBodyReadFailure(_ failure: RequestFailure) -> Bool {
    !(failure.method == "GET" && failure.path.hasSuffix("/children/"))
}

@MainActor
@Observable
final class EditorViewModel {
    enum Mode: Equatable {
        case reading
        case blocks
    }

    enum SaveState: Equatable {
        case idle
        case dirty
        case saving
        case saved
        /// Saved on-device; the server save failed transiently and is queued for
        /// the reconnect/foreground sync (mirrors the coordinator's `.pendingSync`).
        case pendingSync
        case failed(String)
    }

    /// A consume-once request to place the caret or selection; the token makes
    /// repeated requests for the same position distinct.
    struct CursorRequest: Equatable {
        let blockID: UUID
        let offset: Int
        let length: Int
        let token: UUID

        init(blockID: UUID, offset: Int, length: Int = 0) {
            self.blockID = blockID
            self.offset = offset
            self.length = length
            self.token = UUID()
        }
    }

    struct PendingComposition {
        let block: EditorBlock
        let selection: NSRange
    }

    enum DisplaySource: Equatable {
        case none, pendingSave, draft, clean
    }

    /// A pending link sheet. `span` is nil when creating a link; non-nil when
    /// retargeting one the user tapped. `range` is what the new `[label](url)`
    /// replaces, in the block's source coordinates.
    struct LinkEditorRequest: Identifiable, Equatable {
        let id = UUID()
        let blockID: UUID
        let span: InlineLinkSpan?
        let label: String
        let url: String
        let range: NSRange
    }

    var title: String
    var blocks: [EditorBlock] = []
    /// Session-local presentation only. Never persisted or passed to a save/live edit.
    private(set) var hidesCompletedChecklistItems = false
    /// Items ticked from the reading surface that stay on screen, checked, for a beat before
    /// they hide — see `ChecklistSettling`. Session-local presentation, like the switch above.
    private(set) var checklistSettling = ChecklistSettling()
    var checklistReadingPresentation: ChecklistReadingPresentation {
        ChecklistReadingPresentation(
            blocks: blocks, hidingCompleted: hidesCompletedChecklistItems && !isEditing,
            settling: checklistSettling.ids)
    }

    func setHidesCompletedChecklistItems(_ hidden: Bool) {
        guard hidesCompletedChecklistItems != hidden else { return }
        hidesCompletedChecklistItems = hidden
        // Flipping the switch decides every row at once; a pending settle has nothing left to do.
        checklistSettling.removeAll()
    }

    /// A tick or untick from the reading surface while completed items are hidden. A tick keeps
    /// its row on screen, checked, and returns the token to end that with
    /// (`finishChecklistSettling`); an untick — including one that lands mid-settle — returns
    /// nil, and its row simply stays.
    func toggleChecklistSettling(blockID: UUID) -> Int? {
        toggleChecklist(blockID: blockID)
        guard let index = blockIndex(blockID), case .checklistItem(checked: true) = blocks[index].kind else {
            checklistSettling.cancel(blockID)
            return nil
        }
        return checklistSettling.begin(blockID)
    }

    /// Lets a settled tick hide. Returns whether its row is now leaving the reading list.
    @discardableResult
    func finishChecklistSettling(blockID: UUID, token: Int) -> Bool {
        checklistSettling.finish(blockID, token: token)
    }

    /// Ends every pending settle at once, without animating — the view is going away.
    func clearChecklistSettling() {
        checklistSettling.removeAll()
    }

    var rawMarkdown: String = ""
    /// nil = no fetched *or cached* knowledge (the view must not claim "no
    /// subpages"); [] = a real result — fetched this session or restored from
    /// the children cache — with none existing.
    var subpages: [Document]? = nil
    var mode: Mode = .reading
    var isLoading = false
    let availability: OnlineAvailability
    private var loadFailedOffline = false
    var needsOnlineContent: Bool {
        !hasLoadedContent && !isUnavailable && !isDocumentPendingDelete
            && (availability.isOffline || loadFailedOffline)
    }

    var errorKey: L10nKey?
    /// The server's own words about the failure behind `errorKey`, when it had any.
    /// Every 404 maps to `.notFound` and reads as "deleted", so a missing route or a proxy
    /// hiccup is indistinguishable from a deletion without this.
    var errorDetail: String?
    var focusedBlockID: UUID?
    /// True while the editable header title field currently holds focus.
    var isTitleFocused = false
    var cursorRequest: CursorRequest?
    var selection: NSRange?
    /// Native keyboard identity can continue in another model block after a split/merge.
    /// The map only grows (one entry per split or merge) for the view model's lifetime; that is
    /// accepted because retired row ids must stay reserved (see `install`).
    private var inputRowIDs: [UUID: UUID] = [:]

    var slashQueryText: String?
    var lastSyncedAt: Date? = nil
    var hasLocalCopy = false
    /// Native title edits made on-device that the debounced save scheduler has not yet handed
    /// over to `DocumentSaveCoordinator.enqueueReplica`.
    private(set) var hasPendingNativeTitleEdit = false
    /// Server baseline recorded for native saves before any stored draft exists.
    @ObservationIgnored private var nativeServerBaseline: DraftBaseline?
    var updateAvailable = false
    /// Drives the system photo picker. Set by the slash-menu photo item and the
    /// formatting-bar button; cleared by SwiftUI when the picker dismisses.
    var isPhotoPickerPresented = false
    /// True while a picked photo is being prepared, uploaded and confirmed. No
    /// placeholder block exists during this window — the `.image` block is only
    /// inserted on success.
    var isUploadingPhoto = false
    /// Presents the system document picker. Set only through
    /// `requestAttachmentInsertion`, which re-checks `canInsertAttachment`.
    var isAttachmentImporterPresented = false
    /// An attachment upload is in flight. Like the photo flag, no placeholder
    /// block exists during this window: the block is created on success only.
    var isUploadingAttachment = false
    /// Drives the link sheet. Set by the formatting bar's link button and by a
    /// tap on a link's label; cleared on commit or cancel.
    var linkEditor: LinkEditorRequest?
    /// The `[[` the user dismissed with Escape, by block and the `[[`'s offset. Hides the
    /// page picker for that one search only: cleared once those brackets are gone, so a
    /// fresh `[[` — even typed in the same place — opens it again.
    private var dismissedPageLink: PageLinkSessionKey?
    /// The row a hardware arrow key moved to, for one search and one query. Any other
    /// query starts again from the top row, which is the best match.
    private var pageLinkHighlight: PageLinkHighlight?
    /// The cached documents the open `[[` search ranks, read once per search rather than
    /// decoding Home's lists from `UserDefaults` on every keystroke. Not observed: it is a
    /// memo of on-disk state, refreshed whenever a new search starts.
    @ObservationIgnored private var pageLinkCandidateMemo: PageLinkCandidateMemo?
    /// Titles primed by native page-link picks, keyed by signed-in owner so one
    /// account's primed titles are never visible after switching accounts.
    @ObservationIgnored private var recordedNativeDocumentTitles: [UUID: [UUID: String]] = [:]
    /// The block whose text view holds an input method's uncommitted (marked) text, as its
    /// text view last reported it. While it does, UIKit owns those characters — a model write
    /// is not applied to the view until the composition commits, and the commit then
    /// overwrites it — so the `[[` picker neither shows nor picks in that block. Observed, so
    /// the card appears once the composition commits.
    private(set) var markedTextBlockID: UUID?
    /// The block whose model text holds input-method characters nothing has published yet.
    /// `text` is what the replica (peers, saves, drafts) holds for it: the text it had before the
    /// composition, moved to a peer's text when a peer edits the block meanwhile. `original` is the
    /// text the composition began from, which the user's edit is measured against at the commit.
    /// While marked, the model keeps the new characters so the row can lay them out, but
    /// `markDirty` is not called and `publishableBlocks` swaps `text` back in for everything that
    /// serializes the document (the live bridge, `currentMarkdown`, hence every save and draft) —
    /// so even an unrelated edit or a flush mid-composition cannot carry them out. The commit
    /// publishes the characters, even when they equal the last marked text (`updateText` would
    /// otherwise see no change), and clears this.
    @ObservationIgnored private var compositionBaseText: (id: UUID, text: String, original: String)?

    let client: DocsAPIClient
    let documentID: UUID
    let saveCoordinator: DocumentSaveCoordinator
    /// The sign-in this screen loaded under. Its edits are filed under that account and sent
    /// only while it is the one signed in, and its fetches reach the content cache only while the
    /// same sign-in is in front of it — a screen outliving a re-login must neither show nor send
    /// one account's work as another's.
    @ObservationIgnored let loadedSession: SignedInSession

    /// The sign-in this screen loaded under is still the one in front of it. The screen reads
    /// drafts, parked saves and the cache through the live session but files its writes under
    /// `loadedSession`, so while this is false it reconciles, retries and resolves nothing: it
    /// would take another account's draft for its own, replace its own with the server copy,
    /// or delete another account's cached body.
    var loadedSessionIsCurrent: Bool { loadedSession.isCurrent(now: saveCoordinator.signedInSession) }

    /// Another account signed in under this screen, which is being replaced: settle what was
    /// typed (an IME composition included) under the account it belongs to, and let nothing
    /// scheduled run against the new session.
    func endForAccountChange() {
        finishEditing()
        remoteChangeTask?.cancel()
        remoteChangeTask = nil
    }
    /// `siteOrigin(for: serverURL)`, which is what turns a standalone
    /// `[name](url)` line into a `.attachment` block rather than a paragraph.
    ///
    /// Defaulted to "" only so the many existing tests that build a view model
    /// keep compiling; production always passes it (`EditorScreen`). An empty
    /// origin classifies nothing, so a missed one fails **loud** — the insert
    /// verification counts zero attachments and refuses — rather than silently
    /// writing a paragraph where the web expects a file block.
    let serverOrigin: String
    /// Non-nil once a screen has registered. Its `deinit` is what releases the coordinator's
    /// hold — see `noteEditorAppeared`.
    private var openEditorRegistration: OpenEditorRegistration?
    /// Separate writable-editor hold released synchronously when the screen enters the
    /// read-only waiting-classic route so checkpointed creates can finish migrating.
    private var writableEditorRegistration: OpenEditorRegistration?
    @ObservationIgnored private var isOpenEditorWritable = true
    /// Whether this screen counts itself in the coordinator's open editors.
    var isRegisteredOpenEditor: Bool { openEditorRegistration != nil }
    /// Identifies this screen's rewrite-observer registration, so its deferred teardown removes
    /// only its own.
    private var attachmentObserverToken: UUID?
    private var attachmentDataCache: [UUID: Data?] = [:]
    private var attachmentDataCacheVersion = -1
    /// Whose local documents may be minted here — see `SignedInUserStore`. Nil withholds the
    /// sub-page fallback entirely, which fails closed rather than minting an unattributable
    /// record nothing would ever list or replay.
    /// Internal, like `client` and `saveCoordinator`, because the view forwards it to the Pages
    /// drawer's view model. Letting that one default instead gave the drawer a *second* store:
    /// the same answer in production (both read `UserDefaults.standard`), but the two could
    /// silently disagree the moment either is injected, and a drawer whose `userID` is nil shows
    /// none of this device's own pages.
    let signedInUser: SignedInUserStore

    /// The shared delete/pin ladder, the same one the Options sheet goes through. Here it
    /// serves the Subpages list's swipe-to-delete.
    private let actions: DocumentActions
    let contentCache: DocumentContentCacheStore
    let childrenCache: DocumentChildrenCacheStore
    /// Home's cached lists (recent, pinned, shared with me). Only read, as one of the `[[`
    /// page picker's offline sources alongside `childrenCache` and `subpages`.
    let listCache: DocumentCacheStore
    let autosaveInterval: Duration
    /// Delay between media-check readiness polls. Tests pass `.zero`.
    let mediaCheckRetryInterval: Duration
    /// The same log the shared client records into — the screen that pushed this one hands
    /// it over. nil in previews and tests, which simply means no detail is offered.
    let diagnostics: APIDiagnosticsLog?
    /// Whether the native editor is on for this screen; the classic UI-test host injects `false`.
    let nativeEditorEnabled: @MainActor () -> Bool

    private(set) var isDirty = false
    /// Editing is only allowed once content has loaded — otherwise autosave
    /// would overwrite the whole server document with an empty draft.
    private(set) var hasLoadedContent = false
    /// True while `NativeEditorOpen` owns this screen (`.loading`, `.native`, or
    /// `.preservedUnavailable`). Blocks classic `load()`/`revalidate()`/`refresh()`/`apply()`
    /// from overwriting native state or titles.
    private(set) var isNativeRouteActive = false
    /// Set once the document is deleted locally. Unlike `becomeUnavailable()`, the
    /// delete path leaves `hasLoadedContent` true, so a late photo insert would
    /// otherwise re-save — and re-draft — a document that no longer exists.
    private(set) var isDocumentDiscarded = false
    private(set) var displaySource: DisplaySource = .none
    /// A 404/403 declared the document gone. Unlike a delete this is **recoverable**
    /// — the screen stays mounted with its pull-to-refresh, and a 404 can still be a proxy
    /// hiccup (only an *HTML* 404 is separated out, as `.routeNotFound`, and never lands
    /// here). So this is not a latch: it is
    /// discharged by a fetch whose body `apply` actually put on screen
    /// (`markAvailableAgain`, *after* `apply`, gated on `hasLoadedContent`).
    /// Neither weaker rule works — see that method for the two screens they stranded.
    /// While it holds, the local phase must not re-render the purged copy (or the
    /// draft the teardown just wrote) with the terminal message cleared.
    private(set) var isUnavailable = false
    private var savedMarkdown = ""
    private var savedTitle = ""
    private let entryIntent: NewDocumentEntryIntent?
    private var initialTitleFocusPending = false
    private var autosaveTask: Task<Void, Never>?
    /// Debounces revalidation triggered by a live-collaboration change signal, so
    /// a burst of peer edits coalesces into one re-fetch.
    private var remoteChangeTask: Task<Void, Never>?
    /// The debounce window for a remote change signal — injectable so tests need
    /// not wait the full production interval.
    private let remoteChangeDebounce: Duration
    private var dirtySince: Date?
    /// `title` is the server's title as of the fetch that stashed this body — the same fetch
    /// `reconcileClean` already applied it from (titles are never stashed, only bodies) — so
    /// `applyPendingUpdate` can build a baseline that describes the server state it installs.
    private var pendingFreshContent: (markdown: String, title: String?, syncedAt: Date, serverUpdatedAt: Date)?
    /// The server state the on-screen content descends from: a fetched (or
    /// cache-restored) server body's own `updated_at`, or — when a draft is what's
    /// on screen — that draft's own recorded baseline (continuity across a reopen).
    /// Never advanced from `cacheServerCopy` (a dirty screen's edits don't descend
    /// from the just-observed server body) nor at flush time. Threaded into
    /// `enqueue` so a queued draft can later be reconciled against the server via
    /// `draftSyncDecision`. Cleared when the document is torn down.
    private var serverBaseline: DraftBaseline?
    /// Monotonic guard: a completing fetch applies its outcome only if no
    /// newer load()/refresh() superseded it (latest-wins; .task refires on
    /// pop-back and .refreshable re-enters).
    private var revalidationGeneration = 0
    /// Latest-wins guard for the children list: bumped by every loadChildren(),
    /// a successful addSubpage(), and the purge paths, so a stale in-flight
    /// listChildren snapshot can never overwrite (and durably cache) a newer
    /// mutation. Read-only outside the type so tests can pin the bumps whose
    /// interleaving can't be simulated (MockURLProtocol serializes requests).
    private(set) var childrenGeneration = 0
    /// The exact raw markdown the current display was installed from — the
    /// staleness comparison basis. NEVER compare fetched markdown against
    /// serializeMarkdown(blocks)/currentMarkdown(): the serializer
    /// canonicalizes (`*`→`-`, renumbering), which would give every
    /// non-byte-round-tripping document a permanent do-nothing banner.
    private var displayedSourceMarkdown = ""

    /// Continuous typing keeps restarting the trailing debounce; cap the total
    /// deferral so a long burst still persists periodically.
    private static let maxAutosaveDeferral: TimeInterval = 30

    /// How many times to poll media-check before falling back to the URL derived
    /// from the upload key. The default deployment's scanner is the dummy
    /// backend, so readiness is near-immediate.
    private static let mediaCheckMaxAttempts = 5

    /// Friendly copy for every failure in the photo-insert pipeline.
    private static let photoErrorKey: L10nKey = .editor_error_add_photo
    private static let fileErrorKey: L10nKey = .editor_error_add_file
    private static let fileTooLargeErrorKey: L10nKey = .editor_error_file_too_large

    init(
        client: DocsAPIClient,
        documentID: UUID,
        title: String,
        saveCoordinator: DocumentSaveCoordinator,
        entryIntent: NewDocumentEntryIntent? = nil,
        serverOrigin: String = "",
        signedInUser: SignedInUserStore = SignedInUserStore(),
        contentCache: DocumentContentCacheStore = DocumentContentCacheStore(),
        childrenCache: DocumentChildrenCacheStore = DocumentChildrenCacheStore(),
        listCache: DocumentCacheStore = DocumentCacheStore(),
        autosaveInterval: Duration = .seconds(10),
        mediaCheckRetryInterval: Duration = .seconds(1),
        remoteChangeDebounce: Duration = .milliseconds(600),
        diagnostics: APIDiagnosticsLog? = nil,
        availability: OnlineAvailability = OnlineAvailability(),
        nativeEditorEnabled: (@MainActor () -> Bool)? = nil
    ) {
        self.client = client
        self.availability = availability
        self.nativeEditorEnabled = nativeEditorEnabled ?? { saveCoordinator.nativeEditorEnabled() }
        self.documentID = documentID
        self.title = title
        self.saveCoordinator = saveCoordinator
        self.loadedSession = saveCoordinator.signedInSession
        self.entryIntent = entryIntent
        self.serverOrigin = serverOrigin
        self.signedInUser = signedInUser
        self.contentCache = contentCache
        self.childrenCache = childrenCache
        self.listCache = listCache
        self.autosaveInterval = autosaveInterval
        self.mediaCheckRetryInterval = mediaCheckRetryInterval
        self.remoteChangeDebounce = remoteChangeDebounce
        self.diagnostics = diagnostics
        self.savedTitle = title
        // A sub-page whose deletion has landed leaves the Subpages list. The children cache is
        // purged by the coordinator, but `subpages` is this view model's own array — and
        // leaving the row does worse than linger, since the tombstone is gone and it would
        // **un-strike** back into looking like a live document that opens a 404.
        // The shared delete ladder, for the Subpages list's swipe action. Assigned before the
        // observer below, which captures `self`.
        self.actions = DocumentActions(
            client: client, saveCoordinator: saveCoordinator, signedInUser: signedInUser)
        saveCoordinator.observeDocumentDeleted(self) { [weak self] documentID in
            self?.noteDocumentDeleted(documentID)
        }
        saveCoordinator.observeDocumentMoved(self) { [weak self] event in
            self?.noteDocumentMoved(event)
        }
    }

    var isEditing: Bool { mode != .reading }
    var hasPendingNewDocumentEntry: Bool { entryIntent?.isPending == true }

    func setNativeRouteActive(_ active: Bool) {
        isNativeRouteActive = active
    }

    /// Toggles whether this screen holds a writable open-editor claim on `documentID`.
    /// A read-only waiting-classic screen drops the writable hold synchronously so
    /// checkpointed-create migration and attachment cleanup do not deadlock while open.
    func setOpenEditorWritable(_ writable: Bool) {
        guard isOpenEditorWritable != writable else { return }
        isOpenEditorWritable = writable
        guard openEditorRegistration != nil else { return }
        if writable {
            if writableEditorRegistration == nil {
                saveCoordinator.retainWritableOpenEditor(documentID: documentID)
                let coordinator = saveCoordinator
                let id = documentID
                writableEditorRegistration = OpenEditorRegistration {
                    Task { @MainActor in
                        coordinator.releaseWritableOpenEditor(documentID: id)
                    }
                }
            }
        } else if let registration = writableEditorRegistration {
            registration.cancel()
            writableEditorRegistration = nil
            saveCoordinator.releaseWritableOpenEditor(documentID: documentID)
        }
    }

    /// The signed-in account's id, reading `pins.revision` so screens react when
    /// `/users/me/` resolves after launch (`SignedInUserStore` itself is not observable).
    var signedInUserID: UUID? {
        _ = saveCoordinator.pins.revision
        return signedInUser.userID
    }

    /// True while this server document still has classic edits, a queued/in-flight classic
    /// save, or an unfinished checkpointed create waiting to sync.
    var hasWaitingClassicWork: Bool {
        saveCoordinator.hasWaitingClassicWork(documentID: documentID)
    }

    /// Live snapshot of waiting classic edits for the read-only waiting route.
    var waitingClassicContent: DocumentSaveCoordinator.WaitingClassicContent? {
        saveCoordinator.waitingClassicContent(documentID: documentID)
    }

    /// True when waiting classic edits are in a terminal `.failed` state (404/403/rejected).
    var isWaitingClassicFailed: Bool {
        saveCoordinator.isWaitingClassicFailed(documentID: documentID)
    }

    /// True while a classic push for this document is actively on the wire or `.saving`.
    var isWaitingClassicInFlight: Bool {
        saveCoordinator.isWaitingClassicInFlight(documentID: documentID)
    }

    // MARK: - Error state

    /// `errorKey` and `errorDetail` must move together. The detail is only ever rendered
    /// beneath its message, so a detail that outlives one is invisible right up until some
    /// unrelated later message adopts it — a stale "HTTP 500" from a background revalidation
    /// appearing under "Couldn't add the subpage."
    private func showError(_ key: L10nKey, detail: String? = nil) {
        errorKey = key
        errorDetail = detail
    }

    func clearError() {
        errorKey = nil
        errorDetail = nil
    }

    /// Surfaces an online-refresh error for a native document using the diagnostics marker captured
    /// before the request started.
    func recordNativeRefreshError(after marker: Int?) {
        showError(.editor_error_refresh, detail: requestFailureDetail(after: marker, in: diagnostics))
    }

    func recordNativeDiscardError(after marker: Int?) {
        showError(
            .editor_error_refresh,
            detail: saveCoordinator.failureReport(for: documentID)
                ?? requestFailureDetail(after: marker, in: diagnostics))
    }

    /// Marks the document unavailable (404/403) during a native conflict resolution fetch while
    /// preserving any durable replica/draft for recovery.
    func recordNativeUnavailableError(after marker: Int?) {
        becomeUnavailable()
        errorDetail = requestFailureDetail(after: marker, in: diagnostics)
    }

    /// Caption rule 1: unsaved local content wins over "Synced X ago". A stored
    /// draft counts whatever `displaySource` says — a save failing mid-session
    /// leaves `.clean` on screen with the draft (the user's only copy) behind it.
    /// Nothing counts once the document is off screen: `becomeUnavailable` keeps
    /// the draft on purpose (a 403 is revoked access, not a deletion) and the
    /// caption must not claim unsaved content for a document that isn't there.
    ///
    /// This is read on every render of the reading surface (a 60 s `TimelineView`
    /// tick) and `storedDraft` decodes the whole draft store out of UserDefaults,
    /// so the in-memory checks come first. The two guarded reads below are
    /// *exhaustive*, not a shortcut: `enqueue` is the only thing that ever **creates**
    /// a draft, and it sets `pendingSave` synchronously, so
    /// `draft != nil && !isDirty && pendingSave == nil` implies either the save failed
    /// (`.failed`/`.pendingSync`), or the draft was stranded by an earlier session — and
    /// `restoreLocalContent` always installs *that* as `.draft`. The coordinator's other
    /// `draftStore.save` calls (`finish`'s surviving-draft stamp, `resolveConflictKeepingLocal`'s
    /// baseline advance, and `persistConflictOnDraft`'s mirror) only ever **rewrite an existing
    /// draft in place**, so they create nothing these guards could miss. Add a caller that
    /// *creates* one, or make `enqueue` async, and this stops being exhaustive: drop the
    /// guards and read the draft unconditionally.
    var hasUnsavedLocalContent: Bool {
        guard hasLoadedContent else { return false }
        if isDirty || saveCoordinator.pendingSave(documentID: documentID) != nil { return true }
        // A failed or pending-sync save leaves the draft as the user's only copy of
        // that edit (the server hasn't confirmed it), so it is unsaved local content
        // whatever `displaySource` says.
        // Exhaustive on purpose: this is one of the two save funnels the `docs/standards/editor-save.md`
        // invariants are written around, so a new coordinator state must be a compile
        // error here, not fall silently into the least-protective branch.
        switch saveCoordinator.state(for: documentID) {
        case .failed, .pendingSync:
            return saveCoordinator.storedDraft(documentID: documentID) != nil
        case .idle, .saving, .saved:
            return displaySource == .draft && saveCoordinator.storedDraft(documentID: documentID) != nil
        }
    }

    var saveState: SaveState {
        if isDirty { return .dirty }
        switch saveCoordinator.state(for: documentID) {
        case .idle: return .idle
        case .saving: return .saving
        case .saved: return .saved
        case .pendingSync: return .pendingSync
        case .failed(let message): return .failed(message)
        }
    }

    /// Why the save failed (the local reason, then the rejecting request and what the server said),
    /// for the "Couldn't save" alert; nil when the save is not failed.
    var saveFailureDetail: String? {
        saveCoordinator.failureReport(for: documentID)
    }

    /// False where the alert's Retry would do nothing (a rejected create, a frozen native capture).
    var saveFailureOffersRetry: Bool { saveCoordinator.failureOffersRetry(for: documentID) }

    /// The detected sync conflict for this document, if any. The reading surface
    /// shows a "Sync conflict · tap to review" pill and the `ConflictSheetView`
    /// while this is non-nil (reading `@Observable` cross-object state re-renders
    /// live when the coordinator records or clears it).
    var syncConflict: DocumentSaveCoordinator.SyncConflict? {
        saveCoordinator.conflict(for: documentID)
    }

    /// Whether any native replica or native draft state for this document belongs
    /// to the currently signed-in account. Returns false for unreadable markers or
    /// another account's preserved replica so shared devices never surface or act
    /// on another user's conflict or unsaved-draft indicators.
    var isNativeStateOwnedByCurrentUser: Bool {
        let ownership = saveCoordinator.nativeOwnership(documentID: documentID)
        if case .unreadable = ownership { return false }
        let scope =
            ownership.scope
            ?? saveCoordinator.storedDraft(documentID: documentID)?.replica?.scope
            ?? saveCoordinator.pendingSave(documentID: documentID)?.replicaRequest?.reference.scope
        if let scope {
            return signedInUser.userID == scope.ownerUserID
        }
        return true
    }

    /// Native conflict UI (banner, sync caption, conflict sheet) only exposes a
    /// conflict when any native state for this document belongs to the active user.
    var visibleNativeSyncConflict: DocumentSaveCoordinator.SyncConflict? {
        isNativeStateOwnedByCurrentUser ? syncConflict : nil
    }

    // MARK: - Loading

    /// This document exists only on this device — it has a client-minted id the server has
    /// never seen. **Every network path keyed on `documentID` must return before issuing**, or
    /// the request 404s: content and children fetches would tear the screen down through
    /// `becomeUnavailable`, which clears `hasLoadedContent` and leaves a document the user is
    /// actively writing in reading "no longer available".
    ///
    /// Nothing is lost when that happens — the teardown flushes first, the draft survives, and
    /// `releaseHeldSave` refuses for a pending-create id — but the screen is unusable, which is
    /// the whole feature. The save path needs no gate here: the coordinator's four holds
    /// already park every save that would name such an id.
    var isLocalDocument: Bool {
        saveCoordinator.isPendingCreate(documentID: documentID)
    }

    /// The user has asked for this document to be deleted and the server has not been told
    /// yet. Reachable even though every list strikes such a row through and offers an undo
    /// instead of opening it: an in-document link names an id directly, a pushed
    /// `NavigationPath` value outlives the deletion, and on iPad the detail column can still
    /// be holding it.
    ///
    /// Unscoped on purpose (`isPendingDelete`, not its listable sibling): whether *this*
    /// session may see the strikethrough is a question about rows, but a document being
    /// deleted is one nothing should be fetching or editing whoever queued it.
    var isDocumentPendingDelete: Bool {
        saveCoordinator.isPendingDelete(documentID: documentID)
    }

    /// A screen is now writing under this document's id — defer any create replay that would
    /// re-key it. Idempotent, and **held for this view model's lifetime rather than the
    /// view's visibility.**
    ///
    /// Releasing on `onDisappear` is wrong, and the bug it causes is silent. `onDisappear`
    /// means "not visible" — a tab switch, a pushed sub-document, an iPad detail swap — but
    /// `documentID` is a `let` that survives all of those, and the screen comes back. Release
    /// there and the replay runs in exactly that window: it POSTs, migrates the draft onto the
    /// server id, and drops the record. On return, `isLocalDocument` is now false, so the
    /// editor's fetch gates open, `GET documents/{dead-local-id}/…` 404s, and
    /// `becomeUnavailable` reports "no longer available" for a document that just synced and
    /// is sitting in Home. Anything typed after the return is flushed into an `enqueue` for
    /// that dead id, which no hold covers — it PATCHes, 404s, lands `.failed`, and the draft
    /// is stranded under that dead id instead of the migrated document.
    ///
    /// So the hold is owned by a token released in `deinit`, which is the closest thing to
    /// "the screen is actually gone": the view model is `@State`-owned, so it is deallocated
    /// when the view leaves the hierarchy and not before. The release still kicks the sync
    /// funnel, so a migration this screen deferred completes on close rather than waiting for
    /// the next foreground or reconnect.
    /// The `guard` is churn-avoidance, not a balance requirement: assigning a second token
    /// would deallocate the first, which releases, so the count stays right either way. It
    /// saves a pointless retain/release pair and a main-actor hop per repeated `onAppear`.
    func noteEditorAppeared() {
        guard openEditorRegistration == nil else { return }
        saveCoordinator.retainOpenEditor(documentID: documentID, isWritable: false)
        // Registered here, and released by the same token, so it exists for exactly as long as
        // this screen does. It lets the attachment replay rewrite this editor's in-memory copy
        // in the same turn it rewrites the draft — without it, a flush after the record was
        // dropped would reintroduce a placeholder nothing could resolve. Captured weakly: the
        // coordinator outlives every editor.
        // Token-scoped, because the teardown below is deferred: without it a screen that has
        // just been popped could clear the observer a freshly-pushed screen installed for the
        // same document, and two screens on one document would overwrite each other outright.
        let token = UUID()
        attachmentObserverToken = token
        saveCoordinator.setPendingAttachmentRewriteObserver(
            { [weak self] placeholder, resolved in
                self?.adoptResolvedAttachmentURL(placeholder: placeholder, resolved: resolved)
            }, for: documentID, token: token)
        let coordinator = saveCoordinator
        let id = documentID
        openEditorRegistration = OpenEditorRegistration {
            // `deinit` is nonisolated, so hop rather than call directly. A turn's delay is
            // harmless: the only consumer is the replay, which is itself trigger-driven.
            Task { @MainActor in
                coordinator.setPendingAttachmentRewriteObserver(nil, for: id, token: token)
                coordinator.releaseOpenEditor(documentID: id, wasWritable: false)
            }
        }
        if isOpenEditorWritable {
            saveCoordinator.retainWritableOpenEditor(documentID: documentID)
            writableEditorRegistration = OpenEditorRegistration {
                Task { @MainActor in
                    coordinator.releaseWritableOpenEditor(documentID: id)
                }
            }
        }
    }

    func load() async {
        loadFailedOffline = false
        if isNativeRouteActive {
            isLoading = false
            return
        }
        // **A document waiting to be deleted is not opened.** Say so and stop — before the
        // local phase, which would otherwise render the body from the draft the undo is
        // holding and let the user edit a document they have thrown away, and before any
        // request, which is the whole point of a deletion queued offline. `hasLoadedContent`
        // stays false, so `startEditing` cannot fire and no funnel here can enqueue.
        //
        // Not terminal like `becomeUnavailable`: the state is undoable, and the next `load()`
        // after an undo finds the tombstone gone and proceeds normally.
        if isDocumentPendingDelete {
            // **No `errorKey`.** `EditorView` renders `pendingDeleteNotice` from the predicate
            // itself, so setting one is redundant while the tombstone stands — and it latches:
            // nothing on the un-tombstoning side clears view-model state, so the moment the
            // deletion is undone or refused the key becomes *visible*, as a danger-styled
            // "waiting to be deleted" about a document that is not.
            isLoading = false
            return
        }
        // The terminal 404/403 message survives until a fetch actually puts content
        // back on screen (`markAvailableAgain`). Clearing it here would leave the
        // user staring at revoked content — or at nothing — with no warning.
        // Entering offline mode is not a successful retry of an earlier server or
        // authentication error. Keep that evidence until an online load retries it.
        if !isUnavailable && !availability.isOffline { clearError() }
        // The local phase runs once per installed document: load() re-fires
        // on pop-back (.task) — reinstalling would clobber a dirty editing
        // session with the cached copy. After the first install, load() is
        // revalidate-only. It is skipped entirely for a document declared gone:
        // the purge removed its cache, but the teardown's write-ahead flush may
        // have just written a draft holding the full (revoked) body, and
        // `restoreLocalContent` would happily put it back on screen.
        if !hasLoadedContent {
            updateAvailable = false
            pendingFreshContent = nil
            if !isUnavailable {
                // Sub pages restore alongside the content so the Subpages section
                // renders instantly (and offline); loadChildren revalidates after
                // each successful content fetch.
                if let cachedChildren = childrenCache.children(for: documentID) {
                    subpages = cachedChildren
                }
                restoreLocalContent()
                seedNewlyCreatedDocument()
                enterNewDocumentIfReady()
            }
            // No spinner for a document declared gone: `readingSurface` owns the
            // only `.refreshable`, and swapping it for a `ProgressView` mid-refresh
            // would tear down the very gesture the terminal message invites.
            if displaySource == .none, !isUnavailable {
                isLoading = true
            }
        }
        revalidationGeneration += 1
        let generation = revalidationGeneration
        await revalidate(generation: generation)
        if generation == revalidationGeneration { isLoading = false }
    }

    func pauseLoadingWhileOffline() {
        guard availability.isOffline else { return }
        revalidationGeneration += 1
        childrenGeneration += 1
        isLoading = false
    }

    /// Reconnect revalidates without clearing an unrelated save/action error or replacing
    /// a loaded editing session with its disk copy.
    func reloadAfterReconnect() async {
        guard !availability.isOffline else { return }
        if !hasLoadedContent {
            await load()
        } else {
            revalidationGeneration += 1
            await revalidate(generation: revalidationGeneration)
        }
    }

    /// Local phase: synchronous, no network, no spinner. Chooses the display
    /// source by precedence — in-flight save, stored draft, cached copy.
    private func restoreLocalContent() {
        // A native save's Markdown is only its replica's shadow: the classic
        // editor never shows or edits it (a marker repair could have dropped
        // the document, and the shadow may be another account's).
        if let pending = saveCoordinator.pendingSave(documentID: documentID), pending.replicaRequest == nil {
            install(markdown: pending.markdown, title: pending.title, syncedAt: nil)
            // Continuity: the in-flight/queued content descends from the same server
            // state its draft recorded (enqueue writes both together).
            serverBaseline = saveCoordinator.storedDraft(documentID: documentID)?.baseline
            displaySource = .pendingSave
        } else if let draft = saveCoordinator.storedDraft(documentID: documentID), draft.replica == nil {
            // Shown before any fetch, so a draft is reachable offline. Revalidation decides
            // whether it pushes or asks (a conflict); it never discards it.
            install(markdown: draft.markdown, title: draft.title, syncedAt: nil)
            serverBaseline = draft.baseline
            displaySource = .draft
        } else if let cached = contentCache.content(for: documentID) {
            install(markdown: cached.markdown, title: cached.title, syncedAt: cached.syncedAt)
            serverBaseline = DraftBaseline(
                serverUpdatedAt: cached.serverUpdatedAt, markdown: cached.markdown, title: cached.title)
            displaySource = .clean
        } else {
            displaySource = .none
        }
        hasLocalCopy = displaySource != .none
    }

    /// A document this screen was opened to **create** opens straight into editing, with no
    /// loading screen: its body is empty by construction (the create sends a title and
    /// nothing else), so there is nothing to wait for. Only when the local phase found
    /// nothing — a document created on this device already restored from its seed draft —
    /// and only while the creation intent is still unconsumed, so a reopened or recreated
    /// screen loads like any other document.
    ///
    /// The empty body goes through `install`, and its baseline claims exactly that and no
    /// more: an empty body, with **no** server clock. A clock would let `draftSyncDecision`
    /// prove a push by timestamp alone, so a body the server held at that same instant (one
    /// the create itself wrote) would be abandoned and overwritten. With none, only body
    /// equality proves anything — the server's `""` changes nothing, and any other body it
    /// holds is stashed behind the "Updated" banner and conflicts on the first edit, the same
    /// way as for any other clean document. The first fetch replaces the baseline anyway.
    ///
    /// `syncedAt` is now because the create POST that produced this document has just
    /// landed: the server holds exactly what is on screen, a title and no body.
    private func seedNewlyCreatedDocument() {
        guard displaySource == .none, !isLocalDocument, let entryIntent, entryIntent.isPending else { return }
        install(markdown: "", title: nil, syncedAt: Date())
        serverBaseline = DraftBaseline(serverUpdatedAt: nil, markdown: "", title: title)
        displaySource = .clean
    }

    /// Revalidation: the awaited structured tail of load() — no unstructured
    /// Task. Classification of the outcome happens when the fetch completes.
    /// `generation` guards against a superseded fetch (an earlier load() or
    /// refresh()) applying its outcome after a newer one has already run.
    ///
    /// `terminalOnUnavailable` — whether a 404/403 tears the screen down. True for
    /// the user-facing paths (open, pull-to-refresh); **false** for a background
    /// remote-change prompt, which is no evidence the document is gone (a transient
    /// 404/proxy hiccup, or a co-author's own permission flap) and must never eject
    /// an active editing session over another user's activity.
    private func revalidate(generation: Int, terminalOnUnavailable: Bool = true) async {
        guard loadedSessionIsCurrent, !availability.isOffline else { return }
        let availabilityToken = availability.token
        // A client-minted id 404s, and this is the path whose catch calls `becomeUnavailable`.
        guard !isLocalDocument else { return }
        // And a document queued for deletion is one we are deliberately not asking about — a
        // 404 here is what its own DELETE predicts, and this catch would turn that into the
        // terminal "no longer available", burying an undoable state under a permanent one.
        guard !isDocumentPendingDelete else { return }
        guard !isNativeRouteActive, !saveCoordinator.isNativeOwned(documentID: documentID) else { return }
        let diagnosticsMarker = diagnostics?.marker()
        do {
            // Snapshot before issuing: only the coordinator's state at *issue*
            // time can tell us whether the response might predate our own save.
            let saveMarker = saveCoordinator.saveMarker(documentID: documentID)
            // The sub-page list is issued alongside the body rather than after it, so opening
            // a document costs the slower of the two reads instead of their sum. It is safe to
            // overlap because nothing it writes depends on the body: `loadChildren` has its own
            // latest-wins `childrenGeneration`, which every purge bumps (a 404/403 below, a
            // delete), so a snapshot landing after one is discarded, and one landing before it
            // is purged with the rest. Both `isLocalDocument` and the pending-delete state were
            // checked above, and `loadChildren` re-checks the former. Structured on purpose:
            // a body read that throws or is superseded leaves this scope, which cancels a list
            // read still in flight (its `!Task.isCancelled` guard then drops it); one that
            // already landed was a fresh server answer, and a 404/403 purge clears it anyway.
            async let childrenLoad: Void = loadChildren()
            let fetched = try await client.formattedContent(documentID: documentID)
            let (formatted, leafNesting) = await recoveringLeafNesting(fetched, availabilityToken: availabilityToken)
            guard generation == revalidationGeneration, !Task.isCancelled,
                availability.permitsResponse(for: availabilityToken),
                !isNativeRouteActive, !saveCoordinator.isNativeOwned(documentID: documentID)
            else { return }
            apply(
                formatted: formatted, leafNesting: leafNesting,
                mayPredateLocalSave: saveCoordinator.mayPredateSave(saveMarker)
            )
            markAvailableAgain()
            // Content initialization is complete. Children revalidate separately and must
            // not keep the initialized canvas (or its one-time title focus) behind a spinner.
            if hasLoadedContent { isLoading = false }
            enterNewDocumentIfReady()
            await childrenLoad
        } catch let error as DocsAPIError where error == .notFound || error == .forbidden {
            guard generation == revalidationGeneration, !Task.isCancelled,
                availability.permitsResponse(for: availabilityToken)
            else { return }
            // A background remote-change prompt never tears the screen down: a
            // transient 404/403 here would eject an editing session over a peer's
            // activity. A genuine deletion still surfaces on the next open, pull-to
            // -refresh, or save.
            guard terminalOnUnavailable else { return }
            becomeUnavailable()
            // "No longer available" is a guess: a 404 also means a route this server does
            // not have, or a proxy hiccup. Say what the server actually answered.
            errorDetail = requestFailureDetail(after: diagnosticsMarker, in: diagnostics, where: isBodyReadFailure)
        } catch {
            guard generation == revalidationGeneration, !Task.isCancelled,
                availability.permitsResponse(for: availabilityToken)
            else { return }
            // Transient (.network, .routeNotFound, .server, .rateLimited, .sessionExpired —
            // cookie expiry must not purge the cache): keep the local copy.
            // For .sessionExpired specifically, the shared client's
            // onSessionExpired hook has already raised the app-level re-login
            // sheet; the editor recovers on its next refresh or save.
            // A document already declared gone keeps its terminal message: a
            // transient failure is no evidence that it came back.
            // `.routeNotFound` lands here — a misconfigured server or a proxy eating the
            // path — and that is precisely the failure whose reason nobody can guess. But
            // attach it only where a message actually appears: a silent background failure
            // over a local copy must not leave a detail behind for a later message to adopt.
            let detail = requestFailureDetail(after: diagnosticsMarker, in: diagnostics, where: isBodyReadFailure)
            if isUnavailable {
                showError(unavailableMessageKey, detail: detail)
            } else if displaySource == .none {
                if case .network = error as? DocsAPIError {
                    loadFailedOffline = true
                } else {
                    showError(.editor_error_load, detail: detail)
                }
            }
        }
    }

    /// A live-collaboration change signal: a peer touched the document, so
    /// debounce a **silent** revalidation (no error surfaced — the user did not
    /// ask). It applies the same content rules as the on-open revalidation: a
    /// clean document adopts the new body; an editing session gets the "Updated"
    /// banner rather than a clobber; and our own in-flight saves are protected by
    /// `mayPredateSave`. A live signal is only a *prompt* to re-fetch — nothing is
    /// applied from the socket (there is no CRDT yet). A no-op until the initial
    /// load has content, since `load()` will fetch anyway.
    func noteRemoteChange() {
        guard hasLoadedContent else { return }
        remoteChangeTask?.cancel()
        remoteChangeTask = Task { [weak self] in
            guard let debounce = self?.remoteChangeDebounce else { return }
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            await self?.revalidateFromRemoteChange()
        }
    }

    private func revalidateFromRemoteChange() async {
        // Re-check under the current state: the debounce may have outlived the
        // content (teardown, discard), and a fresh save/refresh may be in flight.
        guard hasLoadedContent, !isDocumentDiscarded else { return }
        revalidationGeneration += 1
        // Non-terminal: a peer's edit is only a prompt to re-fetch, so a transient
        // 404/403 must not tear down the (possibly editing) screen.
        await revalidate(generation: revalidationGeneration, terminalOnUnavailable: false)
    }

    /// Explicit pull-to-refresh. It applies the same content rules as the
    /// passive on-open revalidation — a clean document always shows the latest
    /// server body — and differs only in that it surfaces failures instead of
    /// swallowing them (the user asked, so silence would read as a no-op).
    func refresh() async {
        guard loadedSessionIsCurrent, !availability.isOffline else { return }
        let availabilityToken = availability.token
        guard hasLoadedContent else {
            await load()  // error-state retry: full initial flow, as today
            return
        }
        clearError()
        // A local document has nothing to ask the server about, and asking would 404
        // into the same teardown `revalidate` guards against. A document queued for
        // deletion is the same shape for a different reason: the 404 is expected, and
        // reading it as terminal would bury an undoable state under a permanent one.
        guard !isLocalDocument, !isDocumentPendingDelete else { return }
        guard !isNativeRouteActive, !saveCoordinator.isNativeOwned(documentID: documentID) else { return }
        revalidationGeneration += 1
        let generation = revalidationGeneration
        let diagnosticsMarker = diagnostics?.marker()
        do {
            let saveMarker = saveCoordinator.saveMarker(documentID: documentID)
            // Overlapped with the body read for the same reasons, and under the same
            // structured-cancellation rule, as in `revalidate`.
            async let childrenLoad: Void = loadChildren()
            let fetched = try await client.formattedContent(documentID: documentID)
            let (formatted, leafNesting) = await recoveringLeafNesting(fetched, availabilityToken: availabilityToken)
            guard generation == revalidationGeneration, !Task.isCancelled,
                availability.permitsResponse(for: availabilityToken),
                !isNativeRouteActive, !saveCoordinator.isNativeOwned(documentID: documentID)
            else { return }
            apply(
                formatted: formatted, leafNesting: leafNesting,
                mayPredateLocalSave: saveCoordinator.mayPredateSave(saveMarker)
            )
            // Unreachable while `isUnavailable` — that implies `!hasLoadedContent`, so
            // `refresh()`'s guard already diverted into `load()`. Kept because nothing
            // enforces that invariant and an undischarged terminal state is a dead
            // screen; the invariant itself is pinned by
            // `testUnavailableAlwaysImpliesNoLoadedContent`.
            markAvailableAgain()
            await childrenLoad
        } catch let error as DocsAPIError where error == .notFound || error == .forbidden {
            guard generation == revalidationGeneration, !Task.isCancelled,
                availability.permitsResponse(for: availabilityToken)
            else { return }
            becomeUnavailable()
            errorDetail = requestFailureDetail(after: diagnosticsMarker, in: diagnostics, where: isBodyReadFailure)
        } catch {
            guard generation == revalidationGeneration, !Task.isCancelled,
                availability.permitsResponse(for: availabilityToken)
            else { return }
            showError(
                .editor_error_refresh,
                detail: requestFailureDetail(after: diagnosticsMarker, in: diagnostics, where: isBodyReadFailure))
        }
    }

    /// A 200 whose body `apply` actually put on screen is the server saying the
    /// document is back. Two near-misses, both of which stranded a real screen:
    /// discharging inside `install(...)` misses `reconcileDraft`'s draft-wins exits
    /// (which never install), and discharging *before* `apply` clears the terminal
    /// message for a response `apply` then declines — `mayPredateLocalSave` is true
    /// whenever a save was in flight when the fetch was issued, and this teardown's
    /// own write-ahead flush starts one — leaving a blank body with no error and no
    /// spinner. So: after `apply`, and only if content actually landed.
    private func markAvailableAgain() {
        guard isUnavailable, hasLoadedContent else { return }
        isUnavailable = false
        clearError()
    }

    /// The fetched body with the leaf nesting the server's markdown export flattened put back
    /// from the document's BlockNote tree (`markdownRecoveringLeafNesting`) — or `formatted`
    /// unchanged, which is exactly today's flat rendering.
    ///
    /// Every content read that installs or compares a server body goes through this, *before*
    /// `apply`/`installFetched` see it, so everything downstream — the "server changed" test,
    /// the cache write-through, the baseline, draft reconciliation — works on one body. (They
    /// would agree anyway: `canonicalMarkdown` is leaf-nesting insensitive, so the overlay can
    /// never make a body read as changed or diverged.)
    ///
    /// Strictly best-effort and strictly a read: the second request is made only when the
    /// markdown has the shape the export's flattening produces (`markdownMayHideLeafNesting`)
    /// and the read is still permitted (`availability`), and any failure — a transport error,
    /// a server without the JSON format, a tree that does not match, a tree from a different
    /// write than the markdown (`updated_at`) — returns the markdown as fetched. It never
    /// throws, so it can never turn a successful read into a failed one or reach a catch that
    /// tears the screen down. It awaits, so every caller re-checks its generation, task and
    /// availability *after* it, as it already does after the content fetch; the save marker
    /// was snapshotted before both requests, so `mayPredateSave` covers the pair.
    ///
    /// It also returns the overlay's verdict (`LeafNestingOverlay`), because a flat body means
    /// two different things: `.confirmedFlat` (the tree was read and nothing is nested — a
    /// co-author may have un-nested what this screen shows nested) and `.unknown` (no evidence
    /// either way — which must never un-nest the screen or overwrite a nested cached copy;
    /// see `reconcileClean` and `cacheServerCopy`). Every early return here is `.unknown`.
    private func recoveringLeafNesting(
        _ formatted: FormattedDocumentContent, availabilityToken: OnlineAvailability.Token
    ) async -> (content: FormattedDocumentContent, leafNesting: LeafNestingOverlay) {
        guard let markdown = formatted.content else { return (formatted, .unknown) }
        // Both checks below parse the whole body, so they run off the main actor — they are
        // pure value code over `Sendable` inputs. The cheap substring test stays inline so a
        // body with no link at all (the common case) costs no hop.
        guard markdown.contains("](") else { return (formatted, .unknown) }
        let mayHideNesting = await Task.detached(priority: .userInitiated) {
            markdownMayHideLeafNesting(markdown)
        }.value
        guard mayHideNesting, availability.permitsResponse(for: availabilityToken)
        else { return (formatted, .unknown) }
        guard let tree = try? await client.formattedContentTree(documentID: documentID),
            tree.updatedAt.map({ $0 == formatted.updatedAt }) ?? true
        else { return (formatted, .unknown) }
        let nodes = tree.content
        let origin = serverOrigin
        let overlay = await Task.detached(priority: .userInitiated) {
            leafNestingOverlay(markdown, tree: nodes, serverOrigin: origin)
        }.value
        guard case .recovered(let recovered) = overlay else { return (formatted, overlay) }
        let content = FormattedDocumentContent(
            id: formatted.id, title: formatted.title, content: recovered,
            createdAt: formatted.createdAt, updatedAt: formatted.updatedAt)
        return (content, overlay)
    }

    /// The terminal 404/403 copy. Mentions the draft only when one exists, so it
    /// never promises changes that were never written.
    private var unavailableMessageKey: L10nKey {
        saveCoordinator.storedDraft(documentID: documentID) != nil
            ? .editor_unavailable_with_draft
            : .editor_unavailable
    }

    /// Definitive 404/403: the document is gone or access was revoked. Purge
    /// the durable copy (privacy), disable editing, show the terminal state.
    private func becomeUnavailable() {
        // A late 404 for this screen's session says nothing about the one now signed in, and
        // the teardown below purges that one's cache and holds.
        guard loadedSessionIsCurrent else { return }
        // Persist the in-flight edit **first**, while the blocks still hold it.
        // `enqueue` is write-ahead: it stores the draft before any network call, so
        // even a PATCH that 404s leaves the user's text on disk, and
        // `recoverDrafts()` replays it next launch if the 404/403 turns out to have
        // been transient (a proxy hiccup, a brief permission flap — every 404 maps
        // to `.notFound`). Flushing *after* the teardown below would serialize the
        // emptied block list and overwrite that draft with an empty document.
        flushPendingChanges()
        // An in-flight save can still land after this purge and write the full body
        // back into the cache — on a 403, revoked content reappearing on disk.
        saveCoordinator.suppressLocalWriteThrough(documentID: documentID)
        isUnavailable = true
        contentCache.remove(documentID: documentID)
        childrenCache.remove(parentID: documentID)
        childrenCache.removeDocument(documentID)
        // Discard any in-flight children snapshot — landing after the purge,
        // it would re-cache the list for a revoked document.
        childrenGeneration += 1
        subpages = nil
        hasLocalCopy = false
        lastSyncedAt = nil
        updateAvailable = false
        pendingFreshContent = nil
        // End the editing session before the content goes. `startEditing` guards
        // the *entry* on hasLoadedContent; nothing guards the exit otherwise, and a
        // live autosave timer over an emptied block list is exactly how the flush
        // above would have been undone.
        autosaveTask?.cancel()
        autosaveTask = nil
        dirtySince = nil
        isDirty = false
        mode = .reading
        // A title-focus request the header never claimed must not outlive the session it
        // belonged to, or a later manual Edit would select the title as if just created.
        initialTitleFocusPending = false
        focusedBlockID = nil
        cursorRequest = nil
        selection = nil
        slashQueryText = nil
        blocks = []
        rawMarkdown = ""
        displayedSourceMarkdown = ""
        displaySource = .none
        serverBaseline = nil
        hasLoadedContent = false  // startEditing guards on this
        errorKey = unavailableMessageKey
        errorDetail = nil
    }

    /// `mayPredateLocalSave` is the coordinator's verdict, taken when the fetch
    /// was *issued*, on whether this response could have been served from the
    /// server's pre-save state (see `DocumentSaveCoordinator.mayPredateSave`).
    /// `leafNesting` is what the document's block tree said about the body's leaf
    /// nesting (`recoveringLeafNesting`); it only ever decides which spelling of the
    /// same content is kept, never whether content changed.
    private func apply(
        formatted: FormattedDocumentContent, leafNesting: LeafNestingOverlay, mayPredateLocalSave: Bool
    ) {
        guard loadedSessionIsCurrent, !isNativeRouteActive, !saveCoordinator.isNativeOwned(documentID: documentID),
            !hasPendingNativeTitleEdit
        else { return }
        // This fetch raced one of our own saves, so its body may be the one that
        // save just replaced. Take nothing from it — not the body, not the cache
        // entry, and not the server baseline (the early return leaves
        // `serverBaseline` untouched) — since a later full-overwrite save would
        // push the resurrected body to the server. Only the display source is
        // settled, so the next fetch isn't stranded.
        if mayPredateLocalSave {
            unpinSettledPendingSave()
            return
        }
        // Past that guard this response postdates our own saves, so its title is the newest the
        // server is known to hold. Record it here — the one point every branch below passes
        // through — so `adoptQueuedTitleIfUnseen` can never prefer a title older than one we
        // have actually seen. It is *not* applied to the screen here: which branch may touch the
        // on-screen title, and when, is the subject of the rules below.
        if let serverTitle = formatted.title {
            saveCoordinator.noteServerTitle(documentID: documentID, title: serverTitle)
        }
        // Classify against *current* state: edits may have begun while the
        // fetch was in flight.
        if saveCoordinator.pendingSave(documentID: documentID) != nil || isDirty {
            // **Detect before caching.** This branch used to return without ever consulting
            // `draftSyncDecision`, which made the entire safety net depend on *keystroke
            // timing*: a queued offline draft whose revalidation proved the server had moved
            // on would be reconciled (and the push held) — unless the user happened to type
            // one character while that fetch was in flight, in which case `isDirty` diverted
            // here, no conflict was recorded, and the next autosave full-overwrote the web
            // edit the app had just fetched. Whether a destructive push got checked must not
            // hinge on a race with the user's fingers.
            //
            // Recording is non-destructive — nothing is installed, the edits and the draft
            // stay exactly where they are — and it engages the enqueue-hold, so the pending
            // autosave parks instead of pushing and the pill (which renders while editing)
            // asks. Restricted to `pendingSave == nil` to preserve the coordinator's
            // invariant that a conflict is only ever recorded with no save in flight.
            //
            // Rule 1 is what keeps this from firing against *our own* write: right after our
            // save lands there is no draft, so the stamp has to come from the coordinator —
            // hence `lastConfirmedPush(documentID:)`. Without it, `serverBaseline` (which a
            // save deliberately does not advance) would make our own just-pushed body read
            // as a diverged server.
            // A save **on the wire** is the only thing that blocks detection (a conflict may
            // only be recorded with no save in flight). Note that this is *not* the same as
            // `pendingSave != nil`: a save sitting in `queued` with nothing in flight can only
            // be one the conflict hold parked, and gating on `pendingSave` would then block
            // detection for exactly the documents that already have a conflict — so they could
            // never have it released.
            if saveCoordinator.hasSaveInFlight(documentID: documentID) {
                // **Do not throw the observation away.** If that save fails, nothing reached the
                // server, the draft survives with a stale baseline, and the next flush would
                // full-overwrite the body we just fetched and cached. Hand it to the coordinator,
                // which re-decides in `finish` once the invariant holds again.
                saveCoordinator.noteServerObservedDuringSave(
                    documentID: documentID, serverUpdatedAt: formatted.updatedAt,
                    markdown: formatted.content ?? "")
            } else {
                // **Do not require a baseline.** `serverBaseline` is nil exactly for a *legacy*
                // (baseline-less) draft — one written by a build from before `DraftBaseline`
                // existed, which persists across the app update that adds it. Bailing out on nil
                // meant such a draft, once dirty, got **no detection at all**: the fetch proved
                // the server had moved on, nothing was recorded, no hold engaged, and the next
                // autosave full-overwrote the co-author's edit the app had just fetched. That is
                // the very keystroke-timing hole this branch exists to close, still open on the
                // one class of draft that has no baseline to protect it. `draftSyncDecision`
                // takes an Optional baseline and falls to rule 3 (the legacy clock tolerance) —
                // which needs the **draft's own clock**, not `Date()`: `Date()` is always within
                // tolerance of the server, so rule 3 would answer `.push` unconditionally and the
                // `else` below would clear a live conflict.
                // The title the decision weighs here is the **on-screen** one, because that is
                // what the pending autosave would PATCH: a live typist who renamed the document
                // while a co-author renamed it differently is a genuine conflict, exactly as a
                // queued draft's two renames are.
                let draft = saveCoordinator.storedDraft(documentID: documentID)
                switch draftSyncDecision(
                    baseline: serverBaseline,
                    lastPushedMarkdown: saveCoordinator.lastConfirmedPush(documentID: documentID),
                    localMarkdown: currentMarkdown(),
                    draftTitle: title,
                    draftUpdatedAt: draft?.updatedAt ?? dirtySince ?? Date(),
                    serverTitle: formatted.title,
                    serverUpdatedAt: formatted.updatedAt,
                    serverMarkdown: formatted.content ?? "")
                {
                case .conflict, .discardServerWins:
                    // `.discardServerWins` is not "no conflict" — it is rule 3 firing for a
                    // legacy draft the server has moved past, which is visible unsaved work.
                    // `runSyncPass` and `reconcileDraft` both record a conflict for it.
                    saveCoordinator.recordConflict(documentID: documentID, serverUpdatedAt: formatted.updatedAt)
                case .push(let pushTitle, let evidence):
                    // Nothing left to ask about — but only if the push is *proven*, not merely
                    // clock-tolerated. See `releaseConflictIfProven`.
                    _ = releaseConflictIfProven(evidence, serverUpdatedAt: formatted.updatedAt)
                    // A one-sided rename must be merged here, not left to the flush.
                    // `reconcileDraft` — the other adopter — is unreachable while the screen is
                    // dirty (this branch returns first), so a stored draft would keep its
                    // pre-rename title; and `adoptQueuedTitleIfUnseen` prefers a draft's title
                    // over the server's, because unsaved local work normally *is* the newer one.
                    // The rename would then be PATCHed away by the very flush meant to merge it.
                    adoptServerTitle(pushTitle)
                }
            }
            cacheServerCopy(formatted, leafNesting: leafNesting)
            return
        }
        // A draft outliving its save (the save failed) is unsaved work no matter
        // which source installed the screen — a save failing mid-session leaves
        // `.clean` on screen with the draft behind it. The rules in
        // `reconcileDraft`, never `displaySource`, decide whether the server may
        // replace it.
        if let draft = saveCoordinator.storedDraft(documentID: documentID) {
            displaySource = .draft
            reconcileDraft(formatted, draft: draft, leafNesting: leafNesting)
            return
        }
        switch displaySource {
        case .pendingSave, .clean, .draft:
            // `.pendingSave` reaching here means the save that owned the screen
            // landed (a failed one leaves the draft caught above) and this fetch
            // postdates it. `.draft` means the draft is gone but nothing reset the
            // source — a save cleared it (the marker is per-fetch, so a fetch
            // issued *after* that save reads a fresh count and arrives here),
            // `resolveConflictKeepingServer` discarded it, or the document was deleted. Either way
            // nothing local is left to protect, so the screen holds an ordinary
            // clean copy. Leaving the source pinned would strand it forever: every
            // later revalidation *and* every pull-to-refresh would no-op in silence.
            displaySource = .clean
            reconcileClean(formatted, leafNesting: leafNesting)
        case .none:
            installFetched(formatted, leafNesting: leafNesting)
        }
    }

    /// The save that owned the screen has settled, so `.pendingSave` no longer
    /// describes it. Reclassify without touching content — the response that
    /// triggered this is untrustworthy — so the next fetch reconciles normally.
    /// A dirty screen is left alone: no source describes it, and the dirty rule
    /// short-circuits every later `apply` until it flushes anyway.
    private func unpinSettledPendingSave() {
        guard displaySource == .pendingSave, !isDirty,
            saveCoordinator.pendingSave(documentID: documentID) == nil
        else { return }
        displaySource = saveCoordinator.storedDraft(documentID: documentID) != nil ? .draft : .clean
    }

    /// An unsaved draft owns the screen: it is never overwritten or discarded
    /// automatically by a revalidation or refresh. When the server has moved on,
    /// the draft stays on screen and a conflict asks the user to choose.
    private func reconcileDraft(
        _ formatted: FormattedDocumentContent, draft: PendingDraft, leafNesting: LeafNestingOverlay
    ) {
        guard loadedSessionIsCurrent else { return }
        // The on-screen content is the draft, so it descends from the draft's own
        // recorded baseline.
        serverBaseline = draft.baseline
        // Nothing is on screen: `becomeUnavailable` tore it down, and its own
        // write-ahead flush is what wrote this draft. The draft is the user's only
        // copy, so put it back — every branch below then reasons about content that
        // is actually displayed, as they all assume.
        let recovered = !hasLoadedContent
        if recovered {
            install(markdown: draft.markdown, title: draft.title, syncedAt: nil)
            displaySource = .draft
            hasLocalCopy = true
        }
        // A save that failed or is queued for sync *this session* leaves a draft the
        // user is looking at — the "Couldn't save" retry (`.failed`) or "syncs when
        // online" caption (`.pendingSync`) is on screen, and the draft is their only
        // copy of that edit. Don't re-enqueue it behind that affordance; only detect
        // conflicts and adopt a remote rename. The comparison mixes clocks —
        // `draft.updatedAt` is the device's, `formatted.updatedAt` the server's *last
        // write* — so a device running slow shrinks the window from the draft's side,
        // and even the user's own partially-landed save (content PATCH applied, title
        // PATCH failed) can then read as "newer than the draft".
        switch saveCoordinator.state(for: documentID) {
        case .failed, .pendingSync:
            // Keeping the draft is not the same as staying blind to the server. Skipping
            // *detection* here — not just the discard — left the one hole this whole PR
            // exists to close: this fetch has just proved the server moved on, but with
            // no conflict recorded the coordinator's enqueue-hold never engages, so the
            // user's next "tap to retry" (`saveNow`, which enqueues straight through)
            // full-overwrites the very web edit we already fetched. Recording is
            // non-destructive — the draft still stays on screen and nothing is installed —
            // and it is strictly more protective: the retry is held and the pill asks first.
            // Exhaustive, NOT `if case .conflict … else clear`. `.discardServerWins` is not
            // "no conflict": it is rule 3 firing for a **legacy** (baseline-less) draft the
            // server has moved past — and `runSyncPass` deliberately records a conflict for
            // exactly that state, because the draft is visible unsaved work and the only other
            // funnel is a retry tap that overwrites the newer server copy with no prompt.
            // Treating it as "resolved" here cleared that record on the next pull-to-refresh
            // and re-opened the very hole it was added to close.
            switch draftSyncDecision(
                baseline: draft.baseline,
                lastPushedMarkdown: draft.lastPushedMarkdown,
                localMarkdown: draft.markdown,
                draftTitle: draft.title,
                draftUpdatedAt: draft.updatedAt,
                serverTitle: formatted.title,
                serverUpdatedAt: formatted.updatedAt,
                serverMarkdown: formatted.content ?? "")
            {
            case .conflict, .discardServerWins:
                saveCoordinator.recordConflict(documentID: documentID, serverUpdatedAt: formatted.updatedAt)
            case .push(let pushTitle, let evidence):
                // Genuinely nothing left to ask about — but only on *proven* evidence.
                _ = releaseConflictIfProven(evidence, serverUpdatedAt: formatted.updatedAt)
                // A co-author renamed the document and the user didn't (the only way the resolved
                // title can differ from the draft's). The retry funnel for this state is
                // `saveNow`, which PATCHes `savedTitle` straight through with no reconcile of its
                // own — so without adopting here, tapping "retry" reverts their rename. Adopting
                // is non-destructive: it is *their* draft body that is retried, only under the
                // title the document actually has now.
                adoptServerTitle(pushTitle)
            }
            cacheServerCopy(formatted, leafNesting: leafNesting)
            return
        default:
            break
        }
        // Reconcile against the server the same way the coordinator's `syncPendingDrafts`
        // does: server-clock-to-server-clock with a content tiebreak for baseline-carrying
        // drafts, falling back to the legacy tolerance rule only for baseline-less ones.
        switch draftSyncDecision(
            baseline: draft.baseline,
            lastPushedMarkdown: draft.lastPushedMarkdown,
            localMarkdown: draft.markdown,
            draftTitle: draft.title,
            draftUpdatedAt: draft.updatedAt,
            serverTitle: formatted.title,
            serverUpdatedAt: formatted.updatedAt,
            serverMarkdown: formatted.content ?? "")
        {
        case .push(let pushTitle, let evidence):
            // No longer a conflict (if it ever was): release any stale hold before enqueuing,
            // or the enqueue below would simply park again behind it. But a **clock-only** push
            // is not proof the conflict is gone — releasing on that basis would push a full
            // overwrite over the co-author with no prompt. Keep the hold and re-record.
            guard releaseConflictIfProven(evidence, serverUpdatedAt: formatted.updatedAt) else {
                cacheServerCopy(formatted, leafNesting: leafNesting)
                return
            }
            // `pushTitle`, never `draft.title`: the replay PATCHes a title too, and pushing the
            // one the draft was made with is what silently reverted a co-author's rename. Take it
            // on screen as well, so the title the user sees is the title being pushed — and so
            // `flushPendingChanges`, which PATCHes `title`, can't put the stale one back on the
            // next keystroke.
            adoptServerTitle(pushTitle)
            // The draft still descends from the server (or the server's last writer is
            // us). Cache the fresh body and hand the draft back to the save pipeline —
            // otherwise a stored draft that wins with no save pushing it and no
            // `.failed`/`.pendingSync` affordance has **no funnel at all** (`flush`
            // needs `isDirty`, `recoverDrafts` runs once). Hand it back whichever screen
            // is looking. No storm: `enqueue` makes `pendingSave` non-nil, so `apply`
            // short-circuits before `reconcileDraft` on every later fetch.
            cacheServerCopy(formatted, leafNesting: leafNesting)
            // A save **on the wire** is the only thing that blocks detection (a conflict may
            // only be recorded with no save in flight). Note that this is *not* the same as
            // `pendingSave != nil`: a save sitting in `queued` with nothing in flight can only
            // be one the conflict hold parked, and gating on `pendingSave` would then block
            // detection for exactly the documents that already have a conflict — so they could
            // never have it released.
            if saveCoordinator.hasSaveInFlight(documentID: documentID) {
                // **Do not throw the observation away.** If that save fails, nothing reached the
                // server, the draft survives with a stale baseline, and the next flush would
                // full-overwrite the body we just fetched and cached. Hand it to the coordinator,
                // which re-decides in `finish` once the invariant holds again.
                saveCoordinator.noteServerObservedDuringSave(
                    documentID: documentID, serverUpdatedAt: formatted.updatedAt,
                    markdown: formatted.content ?? "")
            } else {
                saveCoordinator.enqueue(
                    documentID: documentID, title: pushTitle, markdown: draft.markdown,
                    baseline: adoptedBaseline(draft.baseline, draftTitle: draft.title, pushingTitle: pushTitle),
                    editedIn: loadedSession)
            }
        case .conflict:
            // The server moved on under a baseline-carrying draft. Record it so the
            // reading-surface pill and `ConflictSheetView` ask the user; keep the draft
            // on screen (never install), and let the coordinator's enqueue-hold block
            // any autosave push until the user resolves it. `markAvailableAgain` is
            // unaffected — this never installs, so `isUnavailable` gating is untouched.
            saveCoordinator.recordConflict(documentID: documentID, serverUpdatedAt: formatted.updatedAt)
            cacheServerCopy(formatted, leafNesting: leafNesting)
        case .discardServerWins:
            // A legacy (baseline-less) draft the server has moved past is still the user's
            // waiting work: it is never discarded automatically. Ask, exactly as `runSyncPass`
            // does for this state — keep the draft on screen, record the conflict, and let the
            // user choose Keep mine / Keep the server version.
            saveCoordinator.recordConflict(documentID: documentID, serverUpdatedAt: formatted.updatedAt)
            cacheServerCopy(formatted, leafNesting: leafNesting)
        }
    }

    /// A `.push` releases a standing conflict **only when it carries content evidence.**
    ///
    /// Rules 0–2 prove something about the body (the server holds ours, or holds what we
    /// pushed, or ours descends from it), so a conflict really is gone. **Rule 3 proves
    /// nothing** — it only says the draft's *client* clock is within tolerance of the server's
    /// `updated_at`. And the user typing *after* a conflict was surfaced bumps that clock past
    /// the server's, so rule 3 then starts answering `.push` for a baseline-less draft whose
    /// conflict is still standing and still persisted. Releasing on that basis discarded the
    /// hold and full-overwrote the co-author with no pill and no prompt — the persisted hold's
    /// whole purpose is to survive exactly that relaunch. So a clock-only push re-records
    /// instead. Returns false when the conflict stands and the caller must not proceed.
    private func releaseConflictIfProven(_ evidence: PushEvidence, serverUpdatedAt: Date) -> Bool {
        if evidence == .clockToleranceOnly, saveCoordinator.conflict(for: documentID) != nil {
            saveCoordinator.recordConflict(documentID: documentID, serverUpdatedAt: serverUpdatedAt)
            return false
        }
        saveCoordinator.clearResolvedConflict(documentID: documentID)
        return true
    }

    /// The native reader keeps the same server-exported offline copy as the
    /// classic reader, without installing markdown, advancing its baseline or
    /// starting the classic editor's children/live/save paths.
    /// This refresh covers content only, not the children cache. `isCurrent`
    /// is the native open's own check (generation and account), so a response
    /// for a closed open, a sign-out or a deletion never re-caches the body.
    func refreshOfflineCacheForNativeReader(
        isCurrent: () -> Bool, hasUnsavedNativeWork: () -> Bool = { false }
    ) async throws -> Bool {
        guard !Task.isCancelled, !availability.isOffline, !isLocalDocument, !isDocumentPendingDelete,
            !isDocumentDiscarded
        else { return false }
        let token = availability.token
        let marker = saveCoordinator.saveMarker(documentID: documentID)
        let fetched = try await client.formattedContent(documentID: documentID)
        let (formatted, leafNesting) = await recoveringLeafNesting(fetched, availabilityToken: token)
        guard !Task.isCancelled, availability.permitsResponse(for: token), !isDocumentPendingDelete,
            !isDocumentDiscarded, isCurrent(), !saveCoordinator.mayPredateSave(marker),
            !saveCoordinator.hasSaveInFlight(documentID: documentID),
            saveCoordinator.pendingSave(documentID: documentID) == nil
        else { return false }
        cacheServerCopy(formatted, leafNesting: leafNesting)
        applyNativeServerContent(
            formatted: formatted, leafNesting: leafNesting, hasUnsavedNativeWork: hasUnsavedNativeWork())
        return true
    }

    /// Silent cache update while local edits own the screen — next open (or
    /// the coordinator's own conflict handling) deals with freshness.
    private func cacheServerCopy(_ formatted: FormattedDocumentContent, leafNesting: LeafNestingOverlay) {
        // The cache entry records the fresh server body and its `updated_at`, so a
        // later open can build a baseline from it. The in-memory `serverBaseline` is
        // deliberately *not* advanced here: the on-screen edits do not descend from
        // this just-observed server body, and moving the baseline forward would let
        // a queued push sail past the conflict check over a web edit we just saw.
        //
        // A flat read the tree could not vouch for (`.unknown`) keeps a cached copy
        // that nests leaves, when it is the same content: it is the better-informed
        // spelling of exactly what the server holds (`serverCopyKeepingLeafNesting`).
        let markdown = serverCopyKeepingLeafNesting(
            fetched: formatted.content ?? "", overlay: leafNesting,
            known: contentCache.content(for: documentID)?.markdown)
        contentCache.save(
            CachedDocumentContent(
                documentID: documentID,
                title: formatted.title,
                markdown: markdown,
                syncedAt: Date(),
                serverUpdatedAt: formatted.updatedAt
            ), during: loadedSession)
    }

    /// Clean content on screen — nothing local to protect, so a changed server
    /// body is simply installed. Titles are non-destructive and apply silently
    /// in BOTH branches (savedTitle follows so flushPendingChanges never
    /// enqueues a spurious save); applying only the title while stashing the
    /// body was the "remote edits never show up, only the title does" bug.
    ///
    /// The one exception is an open editing session: swapping the document out
    /// from under the caret is destructive, so the fetched body waits behind
    /// the "Updated" banner, which surfaces once editing ends. (A dirty session
    /// never reaches here — `apply` returns early — and `startEditing`/
    /// `markDirty` drop the stash, so local work always wins.)
    private func reconcileClean(_ formatted: FormattedDocumentContent, leafNesting: LeafNestingOverlay) {
        guard loadedSessionIsCurrent else { return }
        // `apply` only reaches here with **no pending save, no stored draft, and not dirty** —
        // i.e. no local work exists at all. A conflict record therefore has nothing left to
        // protect and cannot be a live one, so release it. Nothing else would: every other
        // clear happens on a path that requires local work, so a conflict that has become moot
        // (the co-author reverted; our own push landed; the user discarded their edit) would
        // otherwise park every future save for this document forever behind a question with
        // nothing left to ask — and leave a destructive "Keep the server version" armed
        // against whatever the user typed next.
        saveCoordinator.clearResolvedConflict(documentID: documentID)
        let fetched = formatted.content ?? ""
        let now = Date()
        if let fetchedTitle = formatted.title, fetchedTitle != title {
            title = fetchedTitle
            savedTitle = fetchedTitle
        }
        // What this read establishes the server holds. Normally the fetched body; but a flat
        // read the block tree could not vouch for (`.unknown` — a failed tree read, a server
        // without the JSON format, a stale pairing) is no evidence the screen's nesting is
        // gone, so a nested screen holding the same content keeps its spelling — on screen,
        // in the cache, and in the baseline (`serverCopyKeepingLeafNesting`). Without that,
        // one failed tree read wrote the flat export over the nested cached copy, and the
        // next open (offline, or with the tree read failing again) showed it flat.
        let serverCopy = serverCopyKeepingLeafNesting(
            fetched: fetched, overlay: leafNesting, known: displayedSourceMarkdown)
        contentCache.save(
            CachedDocumentContent(
                documentID: documentID,
                title: title,
                markdown: serverCopy,
                syncedAt: now,
                serverUpdatedAt: formatted.updatedAt
            ), during: loadedSession)
        if serverChanged(fetched: fetched) {
            if isEditing {
                // Stash behind the "Updated" banner without installing. The
                // on-screen (older) body still owns `serverBaseline` — the caret is
                // in it, so any edit descends from it, not from this stashed copy.
                // NOTE: `startEditing` *hides* the banner but deliberately **keeps** this stash
                // (destroying it there would blind `markDirty`); `markDirty` is what drops
                // it — and records a conflict as it does, since abandoning a server body we
                // fetched and showed the user is exactly what the next autosave would
                // otherwise overwrite unasked. See `abandonPendingFreshContent`.
                pendingFreshContent = (
                    markdown: fetched, title: formatted.title, syncedAt: now, serverUpdatedAt: formatted.updatedAt
                )
                updateAvailable = true
            } else {
                install(markdown: fetched, title: nil, syncedAt: now)
                serverBaseline = DraftBaseline(
                    serverUpdatedAt: formatted.updatedAt, markdown: fetched, title: formatted.title)
                updateAvailable = false
                pendingFreshContent = nil
            }
        } else if !isEditing, fetchedMarkdownRevealsLeafNesting(serverCopy, over: serializeMarkdown(blocks)) {
            // Same content, but the fetch restored leaf nesting the screen shows flat (a body
            // cached before the overlay, or while it could not run). Nothing local exists to
            // protect — this branch has no draft, no pending save, no dirt — and outside an
            // editing session no caret either, so show the structure now rather than on the
            // next open. Mid-edit it waits: a nesting-only change is not worth a banner.
            //
            // **Compared against the blocks, never `displayedSourceMarkdown`.** A reveal that
            // arrives mid-edit falls to the final branch, which converges the comparison basis
            // on the nested spelling while the blocks stay flat — so a check against that basis
            // short-circuits on every later fetch (`fetched == displayed`), the nesting is never
            // installed, and the next edit's save un-nests it on the server. The blocks are what
            // the screen shows, and with no local work (the only way here) they are the source.
            // And `serverCopy`, not `fetched`: a later read whose tree fails (`.unknown`) still
            // carries the nested spelling that deferred reveal established, so it applies too.
            install(markdown: serverCopy, title: nil, syncedAt: now)
            serverBaseline = DraftBaseline(
                serverUpdatedAt: formatted.updatedAt, markdown: serverCopy, title: formatted.title)
            updateAvailable = false
            pendingFreshContent = nil
        } else if !isEditing, leafNesting == .confirmedFlat,
            blocks.contains(where: { $0.indent > 0 && blockNestsAsLeaf($0) })
        {
            // The reverse: same content, but the screen nests a leaf the server's block tree
            // positively says is not nested — a co-author un-nested it on the web (or the
            // nesting was only ever this device's). Only `.confirmedFlat` may do this: a flat
            // read is also what every failed tree read produces, and that one keeps the
            // screen's nesting (the branch below). Nothing local exists to protect here,
            // and outside an editing session no caret either. Mid-edit it waits, as the
            // reveal above does, and the next revalidation after Done applies it (this check
            // reads the blocks, so the deferral cannot be lost) — the cost being that a save
            // made during that session pushes the nesting back.
            install(markdown: fetched, title: nil, syncedAt: now)
            serverBaseline = DraftBaseline(
                serverUpdatedAt: formatted.updatedAt, markdown: fetched, title: formatted.title)
            updateAvailable = false
            pendingFreshContent = nil
        } else {
            // Raw may differ only cosmetically — converge the comparison
            // basis on the fetched raw so future comparisons settle (or, for a
            // flat read that cannot vouch for nesting, on the nested spelling the
            // screen already shows — see `serverCopy` above).
            displayedSourceMarkdown = serverCopy
            lastSyncedAt = now
            // The server holds what's on screen, so advance the baseline's server
            // timestamp; and any body stashed by an earlier fetch (server since
            // reverted) has nothing left to offer.
            serverBaseline = DraftBaseline(
                serverUpdatedAt: formatted.updatedAt, markdown: serverCopy, title: formatted.title)
            updateAvailable = false
            pendingFreshContent = nil
        }
    }

    private func serverChanged(fetched: String) -> Bool {
        guard fetched != displayedSourceMarkdown else { return false }
        // One definition of canonical form (shared with `draftSyncDecision`), so
        // the two can't drift; the byte-equal early-return above keeps the common
        // no-op case from re-parsing.
        return canonicalMarkdown(fetched) != canonicalMarkdown(displayedSourceMarkdown)
    }

    /// The "Updated" banner tap: swaps in the body stashed while an editing
    /// session held the screen. Guarded so a stray tap can never replace blocks
    /// mid-edit or clobber dirty content.
    ///
    /// The `storedDraft` guard is belt-and-braces: a stash implies no draft today
    /// (`apply` only reaches `reconcileClean` with none, and `markDirty` drops the
    /// stash before any enqueue can create one). It is the one remaining
    /// content-installing path that doesn't consult the draft store, and it has
    /// exactly the shape of the bug review found — install over a draft, then
    /// `saveNow()` pushes the server's own body back.
    func applyPendingUpdate() {
        guard loadedSessionIsCurrent, saveCoordinator.storedDraft(documentID: documentID) == nil else { return }
        guard !isEditing, !isDirty, let pending = pendingFreshContent else { return }
        install(markdown: pending.markdown, title: nil, syncedAt: pending.syncedAt)
        // The stashed body is now on screen, so it becomes the baseline. Its title came from the
        // same fetch and `reconcileClean` applied it on the spot (titles are never stashed), so
        // the baseline records that server state whole.
        serverBaseline = DraftBaseline(
            serverUpdatedAt: pending.serverUpdatedAt, markdown: pending.markdown, title: pending.title)
        displaySource = .clean
        updateAvailable = false
        pendingFreshContent = nil
    }

    /// A successful local delete must purge every local copy — otherwise the
    /// document stays reachable from retained Search/Shared results and
    /// renders its full cached content indefinitely (transient revalidation
    /// failures are swallowed by design).
    func handleDidDelete() {
        contentCache.remove(documentID: documentID)
        childrenCache.remove(parentID: documentID)
        childrenCache.removeDocument(documentID)
        // Discard any in-flight children snapshot — landing after the purge,
        // it would re-cache the list for a deleted document.
        childrenGeneration += 1
        // …and the in-flight *content* fetch, for the same reason: a 200 landing
        // after this purge reaches `apply` → `reconcileClean`, which write-throughs
        // unconditionally, re-caching the body just removed. Every `revalidate` /
        // `refresh` path re-checks its captured generation before `apply` (and
        // before `becomeUnavailable`, so a delete racing a fetch that then 404s
        // doesn't tear down a document already being deleted), so bumping here is
        // all it takes.
        revalidationGeneration += 1
        // End the session before `.onDisappear`'s flush can write a fresh draft
        // (and PATCH) for a document that no longer exists.
        autosaveTask?.cancel()
        autosaveTask = nil
        remoteChangeTask?.cancel()
        remoteChangeTask = nil
        dirtySince = nil
        isDirty = false
        saveCoordinator.discardPendingWork(documentID: documentID)
        serverBaseline = nil
        // A photo upload can still be in flight and would otherwise re-save (and
        // re-draft) the deleted document when it lands. `hasLoadedContent` stays
        // true here, so the insert needs its own gate.
        isDocumentDiscarded = true
    }

    /// A deletion that was **queued** rather than made: end the editing session, but purge
    /// nothing.
    ///
    /// The sibling of `handleDidDelete`, and the difference is the whole point. That one runs
    /// when the server has confirmed the document is gone, so every local copy is dead weight
    /// worth destroying. This one runs while the deletion is still *cancellable*, and the
    /// draft, the create record and the cached body are exactly what the undo restores — so
    /// they stay. `DocumentSaveCoordinator.completePendingDelete` removes them when the
    /// DELETE really lands, in an order a crash cannot tear.
    ///
    /// Everything that could still *write* is stopped, though, for the same reasons
    /// `handleDidDelete` stops it: the flush on disappear would PATCH a document being
    /// deleted, and an in-flight fetch landing afterwards would re-cache it. Nothing is lost
    /// by stopping them — the draft already holds whatever was typed, and if the deletion is
    /// undone the screen reloads from it.
    ///
    /// This is a deliberate exception to "every purge path clears the record": it is not a
    /// purge but a deferral, discharged by exactly two terminals (the undo, or the
    /// completion). It cannot wedge the save pipeline, because nothing can enqueue for a
    /// tombstoned id — the sync pass skips it, the create pass will not resume onto it, and
    /// this screen is on its way out.
    func handleDidQueueDelete() {
        childrenGeneration += 1
        revalidationGeneration += 1
        autosaveTask?.cancel()
        autosaveTask = nil
        remoteChangeTask?.cancel()
        remoteChangeTask = nil
        dirtySince = nil
        isDirty = false
        isDocumentDiscarded = true
    }

    /// Installs the fetched server copy and records it in the content cache.
    ///
    /// `leafNesting` is the overlay's verdict on that body: a flat read the block tree could not
    /// vouch for (`.unknown`) keeps a cached copy that nests leaves when it is the same content
    /// (`serverCopyKeepingLeafNesting`), exactly as revalidation's `reconcileClean` and
    /// `cacheServerCopy` do — otherwise "Keep the server version"
    /// after a failed tree read overwrote the nested cached copy with the flat export.
    private func installFetched(_ formatted: FormattedDocumentContent, leafNesting: LeafNestingOverlay) {
        let now = Date()
        let markdown = serverCopyKeepingLeafNesting(
            fetched: formatted.content ?? "", overlay: leafNesting,
            known: contentCache.content(for: documentID)?.markdown)
        install(markdown: markdown, title: formatted.title, syncedAt: now)
        serverBaseline = DraftBaseline(
            serverUpdatedAt: formatted.updatedAt, markdown: markdown, title: formatted.title)
        // …and record its title, because **not every install comes through `apply`**:
        // `resolveConflictKeepingServer` fetches and installs directly, and it is the one path
        // that also drops the draft — so `adoptQueuedTitleIfUnseen` would fall all the way
        // through to `knownServerTitle` on the next flush and PATCH a title from *before* the
        // copy the user just chose to keep, silently reverting the co-author's rename by way of
        // the very backstop that exists to preserve it. Idempotent for the `apply` paths, which
        // have already noted the same title.
        if let serverTitle = formatted.title {
            saveCoordinator.noteServerTitle(documentID: documentID, title: serverTitle)
        }
        displaySource = .clean
        hasLocalCopy = true
        contentCache.save(
            CachedDocumentContent(
                documentID: documentID,
                title: title,
                markdown: markdown,
                syncedAt: now,
                serverUpdatedAt: formatted.updatedAt
            ), during: loadedSession)
    }

    /// Installs content as the on-screen document. Every path that puts content on
    /// screen routes through here so the dirty baseline (`savedMarkdown`) and the
    /// authoritative reading-mode source (`rawMarkdown`) are never bypassed — skipping
    /// them risks a destructive full-overwrite save of non-round-trippable content.
    private func install(markdown: String, title contentTitle: String?, syncedAt: Date?) {
        resetComposition()
        if let contentTitle, !hasPendingNativeTitleEdit {
            title = contentTitle
        }
        savedTitle = title
        rawMarkdown = markdown
        // An unchanged block keeps its id (`reusingBlockIDs`): the reading surface, the
        // editing canvas, the checklist presentation and the scroll anchor all key on it, so
        // re-minting every id made a one-paragraph revalidation flash the whole document and
        // strand the anchor. A changed, inserted or moved block still gets a fresh id. When
        // nothing changed, `blocks` is not reassigned at all, so nothing observing it re-runs.
        let parsed = reusingBlockIDs(from: blocks, into: parseEditorBlocks(markdown, serverOrigin: serverOrigin))
        if parsed != blocks {
            blocks = parsed
            // A settling tick whose block went away or came back unticked has nothing to settle.
            if !checklistSettling.isEmpty { checklistSettling.prune(keeping: blocks) }
        }
        // `inputRowIDs` is deliberately kept. A surviving block keeps the native text view
        // it had; an id that did not survive keeps its entry reserved, so a block that later
        // comes back under that id (a remote reintroduction) cannot reclaim a row another
        // block inherited. Resetting it now would rebind a surviving `UITextView` to a
        // different surviving block. Fresh ids never collide with any entry.
        // Every content swap (initial load, clean revalidation, explicit "Keep the server
        // version") routes through here, and the focused block may be one that changed or went
        // away, so clearing caret state here makes a dangling caret unrepresentable.
        focusedBlockID = nil
        cursorRequest = nil
        selection = nil
        slashQueryText = nil
        // The dirty baseline uses the same representation currentMarkdown()
        // produces in blocks mode, so an unchanged document never triggers a save.
        // `rawMarkdown` keeps the authoritative loaded source for reading-mode
        // paths (see `currentMarkdown()`), which `blocks` may parse lossily.
        savedMarkdown = serializeMarkdown(blocks)
        displayedSourceMarkdown = markdown
        hasLoadedContent = true
        if let syncedAt {
            lastSyncedAt = syncedAt
        }
    }

    /// The sub-pages the screen renders: the fetched list with this device's unsynced
    /// children merged in at read time.
    ///
    /// Same rule, and the same reason, as Home's root list. `appendChild` puts a synthetic
    /// child into the in-memory `subpages` (never the cache), and a successful
    /// `loadChildren` replaces **both** wholesale with the server's answer — which cannot
    /// contain a document the server has never seen. Without a read-time merge the local
    /// sub-page simply disappears, and if its replay is parked (`.failed`, or blocked for
    /// this build) it is unreachable from every list in the app while its body sits on disk.
    var mergedSubpages: [Document]? {
        _ = saveCoordinator.pendingCreatesVersion
        let local = saveCoordinator.pendingLocalDocuments(
            parentID: documentID, currentUserID: signedInUser.userID)
        // A document the server has never seen provably holds nothing *there*, so its level is
        // known-**empty** rather than unknown. Without this it stays nil forever — `loadChildren`
        // is gated for exactly the same reason and never fills it in — and the section renders a
        // bare "Subpages" heading: no rows, and not even the line that says there are none.
        guard !local.isEmpty else { return isLocalDocument ? [] : subpages }
        // A nil (never-fetched) level stays distinguishable from an empty one: local children
        // are a real answer about this device, so they make the level known.
        return mergedWithLocalDocuments(fetched: subpages ?? [], local: local)
    }

    /// A sub-page whose deletion has landed leaves the level, rather than un-striking back
    /// into a row that opens a 404. `childrenCache.removeDocument` purged the cache; this is
    /// the in-memory array beside it.
    /// This screen's own document is gone from the server, and this screen was not the one
    /// that deleted it — so nothing pops it, and it has to make itself terminal.
    ///
    /// `handleDidDelete` alone is not enough and was actively worse than doing nothing: it
    /// latches `isDocumentDiscarded` while leaving `hasLoadedContent` true, no message, and the
    /// body on screen. `flushPendingChanges` and `saveNow` both return on that latch, so every
    /// keystroke after it reached neither disk nor server nor an error — a live **Save** button
    /// that does nothing, forever. Before, those keystrokes at least produced a draft and a
    /// visible "Couldn't save · tap to retry".
    ///
    /// So the purge runs *and* the screen goes terminal, exactly as a 404/403 revalidation
    /// leaves it: content cleared, `hasLoadedContent` false so editing cannot begin, and the
    /// "no longer available" message on screen. Pull-to-refresh is then the honest recovery —
    /// it re-fetches, 404s, and says the same thing.
    private func handleDeletionLanded() {
        // Order matters: end the session and purge first, then clear the screen. The reverse
        // would serialize an emptied block list into a draft, which is the trap
        // `becomeUnavailable`'s own flush-first comment describes from the other direction.
        handleDidDelete()
        mode = .reading
        focusedBlockID = nil
        cursorRequest = nil
        selection = nil
        slashQueryText = nil
        blocks = []
        rawMarkdown = ""
        displayedSourceMarkdown = ""
        displaySource = .none
        subpages = nil
        hasLocalCopy = false
        lastSyncedAt = nil
        updateAvailable = false
        pendingFreshContent = nil
        isUnavailable = true
        hasLoadedContent = false
        errorKey = unavailableMessageKey
        errorDetail = nil
    }

    private func noteDocumentDeleted(_ documentID: UUID) {
        // **This screen's own document.** The revive is the one completion that runs with an
        // editor open (deferring it would leave the draft stranded and failing under the dead
        // id), so this screen can be left live on an id the server no longer has — where a
        // keystroke would write a fresh draft under it and PATCH into a 404. Ending the
        // session here stops new edits being written under a dead id that can never sync; the
        // body as of the undo is already safe in the revived document.
        guard documentID != self.documentID else {
            handleDeletionLanded()
            return
        }
        subpages?.removeAll { $0.id == documentID }
        // **And invalidate any children fetch in flight** — invariant 0b, the same reason
        // `appendChild` and `handleDidDelete` bump it. A `listChildren` issued before the
        // DELETE landed still names this sub-page, and on resolving would write it back into
        // `subpages` *and* re-create the children-cache entry the coordinator just purged: a
        // tappable row for a deleted document, restored durably on disk and surviving relaunch.
        childrenGeneration += 1
    }

    /// A landed move, as it concerns this screen's Subpages list.
    ///
    /// **Moving the document this editor is showing is a no-op here, deliberately.** A move
    /// changes nothing about the document itself — its content, its drafts, its saves and its
    /// collaboration session are all keyed by an id that has not changed — and this screen
    /// models no parent to update, so there is nothing to tear down and nothing to redraw. The
    /// early return says so rather than leaving it to be inferred from the absence of a branch;
    /// the deletion twin above does the opposite for its own document, and the two must not be
    /// read as parallel.
    private func noteDocumentMoved(_ event: DocumentMoveEvent) {
        guard event.documentID != documentID else { return }
        if event.newParentID == documentID {
            // Filed under the document on screen. Only into a level that has been loaded —
            // nil means "not fetched yet" and must not be fabricated into an answer.
            if let row = event.row, var updated = subpages,
                !updated.contains(where: { $0.id == row.id })
            {
                updated.append(row)
                subpages = updated
            }
        } else {
            subpages?.removeAll { $0.id == event.documentID }
        }
        // **Unconditional**, and here it is required rather than merely conventional: the old
        // parent is not in the announcement, so any `listChildren` in flight for this document
        // may be carrying the moved row either way — a pre-move fetch would restore a row that
        // has left, or install a level that predates one that has arrived, writing the
        // children cache in both cases. Invariant 0b.
        childrenGeneration += 1
    }

    /// Whether this document's deletion is queued and unsent, so its row draws struck through
    /// and its tap offers the undo instead of opening it.
    ///
    /// Scoped to the signed-in account (`isListablePendingDelete`, never the unscoped
    /// protective predicate): tombstones survive sign-out and the lists that show them are neither
    /// account-scoped nor cleared, so an unscoped answer would strike one user's document
    /// through another's list and offer them a button that cancels a deletion they never made.
    ///
    /// The coordinator reads `pendingDeletesVersion` first, so a SwiftUI body calling this
    /// registers the dependency and re-renders the moment a deletion is queued or undone.
    func isDeletePending(_ document: Document) -> Bool {
        saveCoordinator.isListablePendingDelete(
            documentID: document.id, currentUserID: signedInUser.userID)
    }

    /// Cancel the queued deletion of **this** document — the escape hatch on the gated screen.
    ///
    /// Deliberately keyed on the unscoped predicate, unlike the row annotations: this is the
    /// only affordance that does not require finding a list row, and the rows are
    /// account-scoped. A tombstone this session cannot see would otherwise leave the document
    /// permanently unopenable with nothing anywhere able to clear it. Letting whoever is in
    /// front of the screen cancel it is recoverable in a way that dead end is not — the
    /// deletion can simply be made again.
    func undoPendingDeleteForThisDocument() {
        saveCoordinator.cancelPendingDelete(documentID: documentID)
        let coordinator = saveCoordinator
        Task { await coordinator.syncPendingDrafts() }
    }

    /// Cancel a queued deletion for a sub-page, and kick the sync funnel: its draft was
    /// suppressed while the tombstone stood, and undoing is exactly when it becomes
    /// replayable again — waiting for an unrelated foreground or reconnect would strand it.
    func undoPendingDelete(_ document: Document) {
        saveCoordinator.cancelPendingDelete(documentID: document.id)
        let coordinator = saveCoordinator
        Task { await coordinator.syncPendingDrafts() }
    }

    /// Whether deleting this row also throws away sub-pages that exist nowhere else, so the
    /// confirmation can say so.
    func hasLocalSubpages(_ document: Document) -> Bool {
        actions.hasLocalSubpages(document.id)
    }

    /// This screen's own document was deleted **from this screen**, so drop the "no longer
    /// available" message the landing announcement just put up.
    ///
    /// Since every made deletion now announces, deleting the open document from its own
    /// Options sheet reaches `noteDocumentDeleted(self.documentID)` →
    /// `handleDeletionLanded()`, which is written for the case that matters — a co-author or
    /// another device deleted this out from under the reader — and therefore sets
    /// `isUnavailable` and the message. Told about a deletion the user just made and is
    /// already being popped away from, that message is noise at best.
    ///
    /// Everything else `handleDeletionLanded` did stays: the purge, the cancelled autosave,
    /// the cleared content, `isDocumentDiscarded`. This only silences the wording. It runs in
    /// the same main-actor turn as the announcement (`completeImmediateDelete` is synchronous,
    /// and `onDeleted` fires immediately after `delete()` returns), so the intermediate state
    /// is never rendered.
    func noteDeletedFromThisScreen() {
        isUnavailable = false
        clearError()
    }

    /// Delete a sub-page from the Subpages list.
    ///
    /// Guarded on the **parent**, not only on the child: a screen whose own document has been
    /// discarded or is itself waiting to be deleted is on its way out, and its list is stale
    /// by construction — the same reasoning `addSubpage`'s guards give from the other side.
    ///
    /// Nothing removes the row here. `noteDocumentDeleted` — registered in `init` — is the
    /// single writer for `subpages`, and it also bumps `childrenGeneration`, which is
    /// invariant 0b: a `listChildren` issued before the DELETE would otherwise write the row
    /// back into `subpages` *and* re-create the children-cache entry the purge just dropped.
    func deleteSubpage(_ document: Document) async {
        guard !isDocumentDiscarded, !isDocumentPendingDelete else { return }
        // Unreachable by construction — the Subpages list holds children, never this
        // document — but stated rather than assumed, because the teardown it would trigger
        // runs while this very method is still awaiting.
        guard document.id != documentID else { return }
        switch await actions.delete(documentID: document.id) {
        case .deleted, .queued:
            break
        case .failed:
            errorKey = .options_error_delete
        }
    }

    func loadChildren() async {
        guard !availability.isOffline else { return }
        let availabilityToken = availability.token
        // A local document has no children on the server to list — and cannot, since the server
        // has never heard of the id. Sub-pages created under it live in the create records and
        // reach the screen through `mergedSubpages`, which reports that level as known-empty.
        guard !isLocalDocument else { return }
        childrenGeneration += 1
        let generation = childrenGeneration
        let pinRevision = saveCoordinator.pins.revision
        let pinOwner = signedInUser.userID
        guard let results = try? await client.listChildren(documentID: documentID) else { return }
        // Superseded by a newer fetch or a createChild while in flight: a
        // pre-create snapshot must not overwrite (and durably cache) a list
        // missing the just-added child.
        guard generation == childrenGeneration, availability.permitsResponse(for: availabilityToken),
            !Task.isCancelled
        else { return }
        subpages = results.results
        saveCoordinator.pins.didReadFlags(results.results, ownerUserID: pinOwner, fetchedAt: pinRevision)
        childrenCache.save(results.results, for: documentID)
    }

    /// Reflect a new child immediately (and durably) so popping back — possibly offline —
    /// shows it without waiting on a refetch. Only when the current list is actually known
    /// (fetched or cached): appending to a nil (unknown) list would persist a fabricated
    /// one-element "complete" result that hides the document's real children.
    ///
    /// A *local* child is deliberately **not** written into the children cache. An earlier
    /// version argued it was safe there — keyed by parent, purged on the parent's own 404/403,
    /// and re-inserted by the replay — and that carve-out is what let a locally-created
    /// sub-page reach the *next* account: the cache is neither account-scoped nor cleared on
    /// sign-out, and `load()` seeds `subpages` from it synchronously. `mergedSubpages` supplies
    /// the row on every read instead, from the account-scoped `pendingLocalDocuments`, so it
    /// still survives leaving the screen — for its owner only.
    private func appendChild(_ child: Document) {
        // Any in-flight children fetch predates this child — invalidate it.
        childrenGeneration += 1
        if var updated = subpages {
            updated.append(child)
            subpages = updated
            // **Never persist a synthetic.** `DocumentChildrenCacheStore` is neither
            // account-scoped nor cleared on sign-out, so a locally-created child written here
            // survives into the *next* user's session: `load()` seeds `subpages` from it
            // synchronously, `mergedSubpages` can only add and never withhold, and
            // `isPendingCreate` is deliberately unscoped — so the row renders, the editor's
            // fetch gates all return, and the previous user's draft (title and full body) is
            // installed for a stranger to read, edit, or delete. `belongsToSession` gates the
            // two surfaces it was written for; this cache was a third.
            //
            // Nothing is lost by withholding it: `mergedSubpages` merges the *scoped*
            // `pendingLocalDocuments` on every read, which is what puts the row back after a
            // pop-back, offline included.
            childrenCache.save(
                updated.filter { !saveCoordinator.isPendingCreate(documentID: $0.id) }, for: documentID)
        }
    }

    /// True while `addSubpage` is running; the "Add a subpage" button is disabled and a second
    /// call returns nil without a request, so repeated taps during a slow POST cannot mint
    /// duplicate sub-pages.
    private(set) var isAddingSubpage = false

    func addSubpage() async -> Document? {
        guard !isAddingSubpage else { return nil }
        isAddingSubpage = true
        defer { isAddingSubpage = false }
        clearError()
        // **Nothing may be filed inside a document that has just been deleted.** `handleDidDelete`
        // makes the same point about an in-flight photo upload: it leaves `hasLoadedContent` true,
        // so the screen stays interactive for the moment between the Options sheet dismissing and
        // the pop, and anything reachable there needs its own gate. Pre-existing rather than new
        // — the delete clears the create record, so `isLocalDocument` is already false by the time
        // this could be tapped, and the pre-2026-08-06 gate let the button through for exactly the
        // same window — but it is reachable and it is destructive in one shape: offline, the POST
        // below fails `.network`, the fallback mints a sub-page naming a parent record the delete
        // has removed, and with nothing left to gate it the replay POSTs it, the probe 404s, and
        // it is re-rooted. A document the user threw away comes back as a stray root.
        guard !isDocumentDiscarded else { return nil }
        // Nor inside one whose deletion is queued. The screen that deleted it popped and every
        // fresh editor is gated at `load()`, but this one may have been reached by a link or
        // been open already. A child filed here is held by `runCreatePass`'s parent gate until
        // the deletion lands, after which the probe re-roots it — a document the user never
        // asked for, from a parent they threw away.
        // No error is set: `EditorView` renders `pendingDeleteNotice` instead of `errorKey`
        // whenever this predicate is true, so any key set here is unrenderable by construction
        // — and would latch into view once the deletion is undone. The notice is already on
        // screen saying why nothing can be filed here.
        guard !isDocumentPendingDelete else { return nil }
        // **A parent the server has never seen is minted straight away, with no request.** It
        // has no children route to POST to: the call would address
        // `documents/{local-uuid}/children/` and take a 404, which `retryableSaveFailure`
        // rightly refuses to retry — so the fallback below would never fire and the user would
        // get "Couldn't add the subpage" for something perfectly possible. The replay orders
        // the two creates, POSTing this parent before the sub-page that names it.
        //
        // Nothing is appended to `subpages` here. For a local parent it is provably nil (the
        // children fetch is gated and the cache is never keyed by a local id), so `appendChild`
        // would do nothing but bump a fetch generation; `createLocalDocument` bumps
        // `pendingCreatesVersion`, which is what `mergedSubpages` reads to put the row on
        // screen.
        if isLocalDocument {
            guard let ownerUserID = signedInUser.userID else {
                // No account id has ever been learned from `/users/me/`, so a record minted here
                // would be unattributable: never listed, never replayed. Better to say so.
                showError(.editor_error_add_subpage)
                return nil
            }
            if saveCoordinator.localCreateNeedsServerSetup {
                showError(.create_needs_online)
                return nil
            }
            return saveCoordinator.createLocalDocument(
                title: "Untitled subpage", parentID: documentID, ownerUserID: ownerUserID)
        }
        // A path known to be down: skip the POST that would hang to the transport timeout and
        // take the retryable-failure fallback below anyway. Same outcome, no wait.
        if availability.isOffline {
            guard let ownerUserID = signedInUser.userID else {
                showError(.editor_error_add_subpage)
                return nil
            }
            if saveCoordinator.localCreateNeedsServerSetup {
                showError(.create_needs_online)
                return nil
            }
            return saveCoordinator.createLocalDocument(
                title: "Untitled subpage", parentID: documentID, ownerUserID: ownerUserID)
        }
        let child: Document
        do {
            child = try await client.createChild(documentID: documentID, title: "Untitled subpage")
        } catch {
            // Same split as Home's `createDocument`: a failure worth retrying falls back to a
            // local sub-page (not, strictly, one that could not have created anything — a
            // `.network` timeout can hide an applied POST, whose accepted cost is one orphaned
            // *empty* child, since content is enqueued only after migration), which the replay POSTs under this
            // parent later. A rejection on the merits (403 "you may not add children here",
            // a 400) keeps the error — minting there would promise a replay the server will
            // decline again. `.sessionExpired` likewise stays an error; the re-login sheet is
            // already up.
            // Only the *synced*-parent path reaches here; a local parent returned above without
            // ever issuing a request.
            if let apiError = error as? DocsAPIError, retryableSaveFailure(apiError),
                let ownerUserID = signedInUser.userID
            {
                // Online, so "go online" would be the wrong advice: keep the create's own
                // failure rather than minting a classic draft.
                if saveCoordinator.localCreateNeedsServerSetup {
                    showError(.editor_error_add_subpage)
                    return nil
                }
                // **Nothing is appended.** `mergedSubpages` merges the scoped
                // `pendingLocalDocuments` on every read, so the row is on screen either way —
                // but a synthetic pushed into `subpages` is one nothing can ever take back
                // out. `mergedSubpages` short-circuits (`guard !local.isEmpty`) once the
                // record dies and returns `subpages` unfiltered, so deleting this sub-page
                // left its row rendering, tappable, and opening an editor for an id no
                // record names — and offline nothing refetches the level to correct it
                // (`revalidate`'s children read fails, or is cancelled with the body read). The same reasoning
                // the local-parent branch above and `appendChild`'s cache filter already
                // give: the merge layer is the single source of local rows.
                return saveCoordinator.createLocalDocument(
                    title: "Untitled subpage", parentID: documentID, ownerUserID: ownerUserID)
            }
            // Deliberately not `becomeUnavailable()`, unlike the load/refresh paths: a 403
            // here means "you may not add children to this document", not "this document
            // was taken away from you". Tearing the editor down would discard the user's
            // open document over a failed sub-page.
            showError(.editor_error_add_subpage)
            return nil
        }
        appendChild(child)
        return child
    }

    /// Resolves a document link tapped in the reading surface (see `documentLinkAction`)
    /// into the `Document` the view pushes. Returns nil when it can't be reached, in which
    /// case nothing is navigated to.
    ///
    /// Clearing the error on entry is safe: a document declared unavailable renders no
    /// blocks, so it has no link to tap.
    func openLinkedDocument(_ linkedID: UUID) async -> Document? {
        clearError()
        // The reported case is a link to a sub-page, which the Subpages section is already
        // listing. That `Document` is exactly what tapping its `SubpageRow` would push, so
        // reuse it: the tap is instant, and it is the only way the link works offline.
        if let listed = subpages?.first(where: { $0.id == linkedID }) { return listed }
        do {
            return try await client.document(documentID: linkedID)
        } catch DocsAPIError.sessionExpired {
            // The shared client's `onSessionExpired` hook already raised the re-login
            // sheet. A second banner telling the user to "try again" would compete with it.
            return nil
        } catch {
            // Deliberately not `becomeUnavailable()`, unlike the load/refresh paths: a
            // 404/403 here is about the *linked* document and says nothing about the one on
            // screen. Tearing that down would discard it — and any unsaved edit — over a
            // dead link.
            showError(.editor_error_open_link)
            return nil
        }
    }

    // MARK: - Editing session

    /// Whether an editing session may begin — the single predicate `startEditing` guards
    /// on *and* the toolbar's Edit button disables against, so the affordance and the guard
    /// cannot drift into offering a tap that silently does nothing. Deliberately not a
    /// connectivity check: editing offline is supported (the edit is queued as a draft),
    /// and a document whose content never loaded is the case this exists for, on or off.
    ///
    /// A native-owned document is never classic-editable, even with the switch off and
    /// even after a successful save removed its draft. The durable owner marker is the
    /// authority; an unreadable marker also answers owned, so the classic writer cannot
    /// guess its way over a replica.
    /// True when the native editor is enabled against a cached Docs 6 server, no durable
    /// native replica exists yet, and no classic draft protects prior local classic work.
    /// Offline opens must stay read-only until an online open fetches the raw Yjs baseline.
    var isNativeBaselineRequiredOffline: Bool {
        nativeEditorEnabled()
            && saveCoordinator.isCachedDocs6Server()
            && saveCoordinator.nativeOwnership(documentID: documentID) == .none
            && saveCoordinator.storedDraft(documentID: documentID) == nil
            && saveCoordinator.pendingSave(documentID: documentID) == nil
            && !isLocalDocument
    }

    /// True when an unmigrated Docs 6 document fell back to its classic Markdown cache offline
    /// while the native editor is enabled, so the banner explains why editing is disabled.
    var isNativeLimitedOfflineRead: Bool {
        (availability.isOffline || loadFailedOffline) && isNativeBaselineRequiredOffline && hasLocalCopy
    }

    var canStartEditing: Bool {
        hasLoadedContent
            && readOnlyNoteKey == nil
            && !saveCoordinator.isNativeOwned(documentID: documentID)
            && !saveCoordinator.hasCheckpointedCreate(forServerID: documentID)
            && !((availability.isOffline || loadFailedOffline) && isNativeBaselineRequiredOffline)
    }

    /// Why this page is read-only for reasons about the account, explained on the reading surface:
    /// the session's account is not confirmed yet (a re-login whose `/users/me/` has not named
    /// it), or another account on this device has unsent classic edits here that only it can
    /// sync. Reads `pins.revision`, which moves when the account is learned, so editing comes
    /// back by itself.
    var readOnlyNoteKey: L10nKey? {
        _ = saveCoordinator.pins.revision
        _ = saveCoordinator.draftsVersion
        if saveCoordinator.signedInSession.userID == nil { return .editor_read_only_account_unconfirmed }
        if saveCoordinator.hasClassicDraftOfAnotherAccount(documentID: documentID) {
            return .editor_read_only_another_account
        }
        return nil
    }

    /// Called only after initialization/restoration, never from a rerender or reconnect.
    /// Entering via the ordinary gate preserves the unloaded-content save invariant.
    private func enterNewDocumentIfReady() {
        guard canStartEditing, !isUnavailable, !isDocumentPendingDelete,
            entryIntent?.consume() == true
        else { return }
        startEditing(focusingTitle: true)
        initialTitleFocusPending = true
    }

    /// The rendered editing header claims focus once. A recreated screen sharing a consumed
    /// navigation intent starts reading and has no focus request of its own.
    func consumeInitialTitleFocus() -> Bool {
        guard isEditing, canStartEditing, initialTitleFocusPending else { return false }
        initialTitleFocusPending = false
        return true
    }

    /// Native Reading ↔ Editing handoff: consumes a newly-created document entry
    /// intent once so the native editor opens directly in Editing mode and arms
    /// the one-shot title focus request.
    func consumeNativeNewDocumentEntryIfNeeded(canEdit: Bool) -> Bool {
        guard canEdit, !isUnavailable, !isDocumentPendingDelete else { return false }
        if entryIntent?.consume() == true {
            initialTitleFocusPending = true
            return true
        }
        return initialTitleFocusPending
    }

    func consumeNativeInitialTitleFocus(isEditing: Bool, canEdit: Bool) -> Bool {
        guard isEditing, canEdit, initialTitleFocusPending else { return false }
        initialTitleFocusPending = false
        return true
    }

    func clearNativeInitialTitleFocus() {
        initialTitleFocusPending = false
    }

    func startEditing(focusing blockID: UUID? = nil, focusingTitle: Bool = false) {
        guard canStartEditing else { return }
        liveWrite?.prepareForLocalEdit()
        resetComposition()
        clearError()
        // Hide the banner while the caret is in the document (`applyPendingUpdate` is guarded
        // on `!isEditing` anyway) — but **keep the stash, and record nothing**. Entering edit
        // mode is not local work: there is nothing yet that could overwrite the server's copy,
        // so a conflict recorded here would be a *phantom* — a pill and an enqueue-hold on a
        // document with no unsaved changes, which nothing on the clean path would clear and
        // whose "Keep my version" would have nothing to push. And destroying the stash here
        // would blind `markDirty`, which is where the real detection has to happen: it is the
        // moment local work first exists.
        updateAvailable = false
        if blocks.isEmpty {
            let seed = EditorBlock(kind: .paragraph)
            blocks = [seed]
            mode = .blocks
            if !focusingTitle { focusBlock(seed.id, cursorAt: 0) }
            return
        }
        mode = .blocks
        if let blockID, let index = blockIndex(blockID) {
            focusBlock(blockID, cursorAt: (blocks[index].text as NSString).length)
        }
    }

    func finishEditing() {
        liveWrite?.prepareForLocalEdit()
        initialTitleFocusPending = false
        // Done mid-composition: the model holds what the user typed and the text view is about to
        // go away, so treat it as committed — the flush below must publish it, not skip it.
        if markedTextBlockID != nil { markedTextBlockID = nil }
        settleComposition()
        flushPendingChanges()
        // Sync the reading-mode source to the edited blocks so its consumers (Options
        // "copy markdown", a late photo insert) reflect the session's work — but *only*
        // when the blocks diverged from the loaded source. An unedited session must
        // leave `rawMarkdown` as the original markdown, which the block model may parse
        // lossily: the reading-mode photo branch is reachable only after `finishEditing`,
        // so an unconditional resync would make a photo upload landing after Done save
        // `serializeMarkdown(blocks)` and silently normalize a non-round-tripping
        // document nobody edited. Comparing serializations (not raw strings) ignores the
        // canonicalization the parser always applies, so a genuine no-op stays a no-op.
        let serialized = serializeMarkdown(blocks)
        if serialized != serializeMarkdown(parseEditorBlocks(rawMarkdown, serverOrigin: serverOrigin)) {
            rawMarkdown = serialized
        }
        mode = .reading
        focusedBlockID = nil
        cursorRequest = nil
        selection = nil
        slashQueryText = nil
        clearError()
    }

    /// The markdown representation of whatever surface currently owns the content.
    /// Only **blocks** (editing) mode makes `blocks` authoritative. In reading mode
    /// `rawMarkdown` is the loaded source, kept in sync by `install`/`finishEditing`,
    /// while `blocks` may be a lossy parse of it — so a full-overwrite save triggered
    /// while reading (a late photo insert) must carry the source, not the
    /// serialization.
    func currentMarkdown() -> String {
        mode == .blocks ? serializeMarkdown(publishableBlocks) : rawMarkdown
    }

    // MARK: - Block mutations

    func inputRowID(for blockID: UUID) -> UUID {
        inputRowIDs[blockID] ?? blockID
    }

    private func transferInputRow(from sourceID: UUID, to targetID: UUID) {
        let retainedID = inputRowID(for: sourceID)
        // Retain retired IDs until content is replaced: a remote reintroduction
        // must not reclaim an identity that another live block inherited.
        var updated = inputRowIDs
        updated[sourceID] = UUID()
        updated[targetID] = retainedID
        inputRowIDs = updated
    }

    func pendingComposition(from sourceID: UUID, consumedCursorToken: UUID?) -> PendingComposition? {
        guard mode == .blocks, let targetID = focusedBlockID, let index = blockIndex(targetID) else { return nil }
        let request = cursorRequest?.blockID == targetID ? cursorRequest : nil
        guard targetID != sourceID || (request != nil && request?.token != consumedCursorToken) else { return nil }
        let block = blocks[index]
        switch block.kind {
        case .divider, .image, .attachment: return nil
        default: break
        }
        let length = (block.text as NSString).length
        let requested =
            request.map { NSRange(location: $0.offset, length: $0.length) } ?? selection
            ?? NSRange(location: 0, length: 0)
        let offset = min(max(0, requested.location), length)
        let range = NSRange(location: offset, length: min(max(0, requested.length), length - offset))
        let hidden = rendersInlineMarkdown(block.kind) ? InlineMarkdown.layout(of: block.text).syntax : []
        return PendingComposition(block: block, selection: snappedSelection(range, hidden: hidden))
    }

    func updateComposition(blockID: UUID, text: String, selection range: NSRange, isMarked: Bool) {
        flushBeforeSettlingAnotherComposition(than: blockID)
        guard mode == .blocks, let index = blockIndex(blockID) else { return }
        switch blocks[index].kind {
        case .divider, .image, .attachment: return
        default: break
        }
        noteMarkedText(isMarked, in: blockID)
        if focusedBlockID == blockID {
            let length = (text as NSString).length
            let offset = min(max(0, range.location), length)
            let selection = NSRange(location: offset, length: min(max(0, range.length), length - offset))
            self.selection = selection
            cursorRequest = CursorRequest(blockID: blockID, offset: selection.location, length: selection.length)
        }
        if isMarked {
            // Display and layout only: the characters are uncommitted, so nothing is published,
            // saved or drafted until the commit below.
            if blocks[index].text != text {
                holdComposition(of: blockID, publishedText: blocks[index].text)
                blocks[index].text = text
                detachBlocksThatNoLongerNest([blockID])
            }
        } else {
            updateText(blockID: blockID, text: text, committingComposition: true)
        }
    }

    func updateText(
        blockID: UUID, text: String, committingComposition: Bool = false, inputSelection: NSRange? = nil
    ) {
        guard let originalIndex = blockIndex(blockID) else { return }
        let original = blocks[originalIndex].text
        let originalCaret = inputSelection?.location ?? selection?.location ?? (text as NSString).length
        if let inputSelection, focusedBlockID == blockID { selection = inputSelection }
        let hadLocalChange = original != text
        let composing = markedTextBlockID == blockID && !committingComposition
        // Marked characters remain display-only. A committed callback can still carry
        // UIKit's pre-frame buffer, so flush before mutation and rebase that local intent.
        // An existing composition already owns its original/base pair and rebases at publish.
        let hasComposition = compositionBaseText?.id == blockID
        if !composing { liveWrite?.prepareForLocalEdit() } else { flushBeforeSettlingAnotherComposition(than: blockID) }
        guard let index = blockIndex(blockID) else { return }
        var text = text
        if !composing, !hasComposition, original != blocks[index].text,
            hadLocalChange
        {
            let merged = rebasedLiveInput(
                original: original, committed: text, caret: originalCaret, onto: blocks[index].text)
            text = merged.text
            if focusedBlockID == blockID {
                selection = NSRange(location: merged.caret, length: 0)
                cursorRequest = CursorRequest(blockID: blockID, offset: merged.caret)
            }
        }
        if !composing, !hasComposition, !hadLocalChange {
            guard committingComposition else { return }
            text = blocks[index].text
        }
        let charactersChanged = blocks[index].text != text
        // The text view reports marked text before the characters (`noteMarkedText`), so a
        // block still marked here holds an uncommitted composition: keep it for display, publish
        // nothing. A committing call is never held, and a commit that ends with the characters
        // last marked still publishes them (`publishesComposition`).
        let publishesComposition = !composing && compositionBaseText?.id == blockID
        guard charactersChanged || committingComposition || publishesComposition else { return }
        if composing, charactersChanged { holdComposition(of: blockID, publishedText: blocks[index].text) }

        // Markdown typing shortcuts convert a paragraph as soon as its prefix lands — on the
        // commit when an input method is composing: UIKit owns the marked characters until then.
        if !composing, blocks[index].kind == .paragraph, let match = detectMarkdownShortcut(text: text) {
            blocks[index].kind = match.kind
            blocks[index].text = match.remainderText
            slashQueryText = nil
            // The caret stays where the user was typing, shifted back by the
            // consumed prefix — not at the end of any pre-existing text.
            let prefixLength = (text as NSString).length - (match.remainderText as NSString).length
            let caretBefore = selection?.location ?? (text as NSString).length
            let caret = min(max(0, caretBefore - prefixLength), (match.remainderText as NSString).length)
            focusBlock(blockID, cursorAt: caret)
            detachBlocksThatNoLongerNest([blockID])
            markDirtyUnlessComposing(blockID, composing: composing)
            return
        }

        blocks[index].text = text
        slashQueryText =
            focusedBlockID == blockID
            ? slashQuery(text: text, kind: blocks[index].kind, caret: selection?.location) : nil
        if let dismissed = dismissedPageLink, dismissed.blockID == blockID,
            !hasPageLinkOpener(in: text, at: dismissed.anchor)
        {
            dismissedPageLink = nil
        }
        if charactersChanged || publishesComposition {
            if charactersChanged { detachBlocksThatNoLongerNest([blockID]) }
            markDirtyUnlessComposing(blockID, composing: composing)
        }
    }

    /// Publishes an edit to `blockID` through `markDirty`, unless an input method still holds
    /// marked text there: then the block's `compositionBaseText` is kept and the commit publishes.
    private func markDirtyUnlessComposing(_ blockID: UUID, composing: Bool) {
        guard !composing else { return }
        publishComposition(of: blockID)
    }

    /// Starting a composition settles (publishes) another block's, which flushes a pending
    /// remote frame; do that before callers capture an index or the text to hold.
    private func flushBeforeSettlingAnotherComposition(than blockID: UUID) {
        if let held = compositionBaseText, held.id != blockID { liveWrite?.prepareForLocalEdit() }
    }

    /// Remembers the text `blockID` had before its composition so nothing serializes the marked
    /// characters. A second block's composition settles a first one nobody finished.
    private func holdComposition(of blockID: UUID, publishedText: String) {
        if let held = compositionBaseText, held.id != blockID { settleComposition() }
        if compositionBaseText?.id != blockID {
            compositionBaseText = (id: blockID, text: publishedText, original: publishedText)
        }
    }

    /// The edit to `blockID` is committed: stop substituting its old text, rebase the edit onto a
    /// peer's concurrent change to it, and publish.
    private func publishComposition(of blockID: UUID) {
        liveWrite?.prepareForLocalEdit()
        if let held = compositionBaseText, held.id == blockID {
            compositionBaseText = nil
            rebaseComposition(held)
        }
        markDirty()
    }

    /// A peer edited the block while its composition was held (`held.text` is theirs, and what the
    /// replica holds). The user's edit is merged into the peer's text (`rebasedCompositionText`
    /// says how, and where the caret lands), so the bridge forwards peer text -> merged text from
    /// the baseline the replica really has. Only when the peer deleted or edited inside the text
    /// the edit was made to (`nil`) does the committed text stand: it overwrites the peer's text,
    /// consistently from that baseline.
    private func rebaseComposition(_ held: (id: UUID, text: String, original: String)) {
        guard held.text != held.original, let index = blockIndex(held.id) else { return }
        let committed = blocks[index].text
        let caret = selection?.location ?? (committed as NSString).length
        guard
            let merged = rebasedCompositionText(
                original: held.original, committed: committed, caret: caret, onto: held.text),
            merged.text != committed
        else { return }
        blocks[index].text = merged.text
        if focusedBlockID == held.id {
            cursorRequest = CursorRequest(blockID: held.id, offset: merged.caret)
            selection = NSRange(location: merged.caret, length: 0)
        }
    }

    /// Ends the caret session without leaving editing mode, so a sheet's actions are not hidden
    /// under the keyboard. The resign `syncFocus` performs suppresses delegate echoes, so nothing
    /// would settle a composition afterwards: like `finishEditing`, treat marked text as committed
    /// (clear `markedTextBlockID`, else `settleComposition` is a no-op while it is held) and publish it.
    func dismissFocusForSheet() {
        if markedTextBlockID != nil { markedTextBlockID = nil }
        settleComposition()
        focusedBlockID = nil
        cursorRequest = nil
        selection = nil
        slashQueryText = nil
    }

    /// The text views moved focus: a composition left behind on the old block (its unmark never
    /// arrived) is published now rather than waiting for a timer live editing does not have.
    func noteFocusChange() {
        settleComposition()
    }

    /// A new editing session or freshly installed content has no composition in progress.
    private func resetComposition() {
        compositionBaseText = nil
        if markedTextBlockID != nil { markedTextBlockID = nil }
    }

    /// Whether uncommitted marked text sits in the model right now: the block is focused in
    /// editing mode and its text view still reports marked text. A flag outliving that (a missed
    /// unmark, a mode change) must not disable the autosave, so this checks each part.
    private var holdsUnpublishedComposition: Bool {
        guard let held = compositionBaseText else { return false }
        return mode == .blocks && markedTextBlockID == held.id && focusedBlockID == held.id
            && blockIndex(held.id) != nil
    }

    /// Ends a composition that is no longer held without its commit having reached `updateText`
    /// (the text view reported only a selection change, Done, a lost focus): what the model holds
    /// is what the user typed, so publish it.
    private func settleComposition() {
        guard let held = compositionBaseText, !holdsUnpublishedComposition else { return }
        if markedTextBlockID == held.id { markedTextBlockID = nil }
        // A frame-pending peer deletion of the block must land before deciding to publish.
        liveWrite?.prepareForLocalEdit()
        guard blockIndex(held.id) != nil else {
            compositionBaseText = nil
            return
        }
        publishComposition(of: held.id)
    }

    /// The blocks as every peer, save and draft may see them: the composing block (if any) with
    /// the text it had before its uncommitted characters. Equal to `blocks` outside a composition.
    var publishableBlocks: [EditorBlock] {
        guard let held = compositionBaseText, let index = blockIndex(held.id) else { return blocks }
        var published = blocks
        published[index].text = held.text
        return published
    }

    /// A Return or prefix shortcut can move the caret before UIKit realizes that
    /// change. Apply only those in-flight keystrokes to the authoritative target;
    /// the old row's buffer and replacement range still describe the source block.
    func applyPendingKeyboardInput(from sourceID: UUID, text input: String, consumedCursorToken: UUID?) -> Bool {
        guard mode == .blocks, let targetID = focusedBlockID else { return false }
        let pending = cursorRequest?.blockID == targetID ? cursorRequest : nil
        guard targetID != sourceID || (pending != nil && pending?.token != consumedCursorToken) else { return false }
        // An ordinary UIKit edit already returned above without flushing; updateText flushes
        // and rebases it when published. Only a cross-target pending input flushes here.
        let targetExisted = blockIndex(targetID) != nil
        liveWrite?.prepareForLocalEdit()
        // Consume the input only when the flush removed its target; otherwise fall through as before.
        guard let index = blockIndex(targetID) else { return targetExisted }
        let request = cursorRequest?.blockID == targetID ? cursorRequest : nil
        let block = blocks[index]
        switch block.kind {
        case .divider, .image, .attachment: return false
        default: break
        }
        let source = block.text as NSString
        let hidden = rendersInlineMarkdown(block.kind) ? InlineMarkdown.layout(of: block.text).syntax : []
        let requested =
            request.map { NSRange(location: $0.offset, length: $0.length) } ?? selection
            ?? NSRange(location: 0, length: 0)
        let offset = min(max(0, requested.location), source.length)
        var range = snappedSelection(
            NSRange(location: offset, length: min(max(0, requested.length), source.length - offset)), hidden: hidden)
        if input.isEmpty, range.length == 0 {
            let caret = caretBeforeBackspace(from: range.location, hidden: hidden)
            if caret == 0 {
                mergeBlockWithPrevious(blockID: targetID)
                return true
            }
            range = source.rangeOfComposedCharacterSequence(at: caret - 1)
        }
        let allowsNewlines: Bool
        switch block.kind {
        case .codeBlock, .unknown: allowsNewlines = true
        default: allowsNewlines = false
        }
        if input == "\n", !allowsNewlines {
            if range.length > 0 { updateText(blockID: targetID, text: source.replacingCharacters(in: range, with: "")) }
            splitBlock(blockID: targetID, at: range.location)
            return true
        }
        let replacement = allowsNewlines ? input : input.replacingOccurrences(of: "\n", with: " ")
        let previousToken = cursorRequest?.token
        updateText(blockID: targetID, text: source.replacingCharacters(in: range, with: replacement))
        // A newly recognized prefix owns its corrected caret; otherwise advance
        // the pending target and issue a token no older acknowledgement can clear.
        if cursorRequest?.token == previousToken {
            focusBlock(targetID, cursorAt: range.location + (replacement as NSString).length)
        }
        // `updateText` derived the slash menu from the caret before this input; re-derive it now
        // that the caret is where the input left it.
        if let index = blockIndex(targetID) {
            slashQueryText = slashQuery(text: blocks[index].text, kind: blocks[index].kind, caret: selection?.location)
        }
        return true
    }

    /// Autocorrection still addresses the old row, even after Return has moved
    /// its suffix to a new block. Replace only the retained source range; never
    /// copy the old UIKit buffer (or removed leaf syntax) back into the model.
    func applyPendingSourceReplacement(
        blockID: UUID, range originalRange: NSRange, text: String, sourceText: String, consumedCursorToken: UUID?
    ) -> Bool {
        guard mode == .blocks, let focusedBlockID else { return false }
        let sameTarget = focusedBlockID == blockID
        let request = cursorRequest?.blockID == blockID ? cursorRequest : nil
        guard !sameTarget || (request != nil && request?.token != consumedCursorToken) else { return false }
        let targetExisted = blockIndex(blockID) != nil
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID) else { return targetExisted }
        switch blocks[index].kind {
        case .divider, .image, .attachment: return true
        default: break
        }
        let source = blocks[index].text as NSString
        var range = originalRange
        if sameTarget, sourceText != blocks[index].text {
            guard let match = detectMarkdownShortcut(text: sourceText) ?? detectEnterShortcut(text: sourceText),
                match.kind == blocks[index].kind, match.remainderText == blocks[index].text
            else { return true }
            let prefix = (sourceText as NSString).length - source.length
            guard range.location >= prefix else { return true }
            range.location -= prefix
        } else if !sameTarget, !sourceText.hasPrefix(blocks[index].text) {
            return true  // An earlier correction changed these old UIKit coordinates.
        }
        guard range.location >= 0, range.location <= source.length, range.length >= 0,
            range.length <= source.length - range.location
        else { return true }  // The correction addresses text already moved out of this row.
        let replacement: String
        switch blocks[index].kind {
        case .codeBlock, .unknown: replacement = text
        default: replacement = text.replacingOccurrences(of: "\n", with: " ")
        }
        let updated = source.replacingCharacters(in: range, with: replacement)
        if updated != blocks[index].text {
            blocks[index].text = updated
            if sameTarget, let request {
                let replacementLength = (replacement as NSString).length
                func correctedOffset(_ offset: Int) -> Int {
                    if offset <= range.location { return offset }
                    if offset >= range.location + range.length { return offset + replacementLength - range.length }
                    return range.location + replacementLength
                }
                let length = (updated as NSString).length
                let start = min(max(0, correctedOffset(request.offset)), length)
                let end = min(max(start, correctedOffset(request.offset + request.length)), length)
                cursorRequest = CursorRequest(blockID: blockID, offset: start, length: end - start)
                selection = NSRange(location: start, length: end - start)
            }
            detachBlocksThatNoLongerNest([blockID])
            markDirty()
        }
        return true
    }

    func splitBlock(blockID: UUID, at offset: Int, sourceText: String? = nil) {
        let original = sourceText ?? blocks.first { $0.id == blockID }?.text
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID) else { return }
        let block = blocks[index]
        slashQueryText = nil

        // "```swift" or "---" followed by Return converts instead of splitting.
        if block.kind == .paragraph, let match = detectEnterShortcut(text: block.text) {
            blocks[index].kind = match.kind
            blocks[index].text = match.remainderText
            if match.kind == .divider {
                let newBlock = EditorBlock(kind: .paragraph)
                transferInputRow(from: blockID, to: newBlock.id)
                blocks.insert(newBlock, at: index + 1)
                focusBlock(newBlock.id, cursorAt: 0)
            } else {
                focusBlock(block.id, cursorAt: 0)
            }
            markDirty()
            return
        }

        // Enter on an empty nested item steps out one level, taking its own
        // children with it, before it ever escapes the list.
        if block.text.isEmpty, block.indent > 0, let shifted = shiftingListItem(at: index, by: -1, in: blocks) {
            blocks = shifted
            focusBlock(block.id, cursorAt: 0)
            markDirty()
            return
        }

        // Enter on an empty list item escapes back to a paragraph.
        if block.text.isEmpty, isListKind(block.kind) {
            blocks[index].kind = .paragraph
            focusBlock(block.id, cursorAt: 0)
            markDirty()
            return
        }

        let text = block.text as NSString
        let offset = original.map { transformedCaret(old: $0, new: block.text, caret: offset) } ?? offset
        let splitOffset = min(max(0, offset), text.length)
        blocks[index].text = text.substring(to: splitOffset)
        // A new list item keeps its level, and so does whatever a nested leaf (a link line under
        // an item) splits into; anything else starts at the top.
        let splitsNestedLeaf = block.indent > 0 && blockNestsAsLeaf(block)
        let newBlock = EditorBlock(
            kind: continuationKind(after: block.kind),
            text: text.substring(from: splitOffset),
            indent: isListKind(block.kind) || splitsNestedLeaf ? block.indent : 0
        )
        transferInputRow(from: blockID, to: newBlock.id)
        blocks.insert(newBlock, at: index + 1)
        // A half that is still a link line stays where it was nested; a half that no longer is
        // (an empty line, a link cut in two) steps out past the item's nested children rather
        // than ending the list under them and flattening every nested sibling after it.
        if splitsNestedLeaf { detachBlocksThatNoLongerNest([blockID, newBlock.id]) }
        focusBlock(newBlock.id, cursorAt: 0)
        markDirty()
    }

    func mergeBlockWithPrevious(blockID: UUID) {
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID) else { return }
        let block = blocks[index]

        // A nested list item first steps out a level, the way a styled block
        // first converts back to a paragraph: backspace undoes structure before
        // it deletes anything.
        if block.indent > 0, let shifted = shiftingListItem(at: index, by: -1, in: blocks) {
            blocks = shifted
            focusBlock(block.id, cursorAt: 0)
            markDirty()
            return
        }

        // So does a nested link line: it steps out a level (past any siblings it would
        // otherwise orphan — `outdentingLeaf`) before it merges into anything.
        if block.indent > 0, blockNestsAsLeaf(block), let outdented = outdentingLeaf(at: index, in: blocks) {
            blocks = outdented
            focusBlock(block.id, cursorAt: 0)
            markDirty()
            return
        }

        // A styled block first converts back to a paragraph.
        if block.kind != .paragraph {
            blocks[index].kind = .paragraph
            focusBlock(block.id, cursorAt: 0)
            markDirty()
            return
        }

        guard index > 0 else { return }
        let previous = blocks[index - 1]
        switch previous.kind {
        case .divider, .image, .attachment:
            // Leaf blocks (divider, image, attachment) have no text to merge
            // into; backspace at the start of the following block removes the
            // leaf as a unit.
            blocks.remove(at: index - 1)
            focusBlock(block.id, cursorAt: 0)
            markDirty()
        case .codeBlock, .unknown:
            let caret = (previous.text as NSString).length
            if !block.text.isEmpty {
                blocks[index - 1].text += previous.text.isEmpty ? block.text : "\n" + block.text
            }
            transferInputRow(from: blockID, to: previous.id)
            blocks.remove(at: index)
            focusBlock(previous.id, cursorAt: caret)
            markDirty()
        default:
            let caret = (previous.text as NSString).length
            blocks[index - 1].text += block.text
            transferInputRow(from: blockID, to: previous.id)
            blocks.remove(at: index)
            // Merging prose into a nested link line leaves a line that can no longer nest.
            detachBlocksThatNoLongerNest([previous.id])
            focusBlock(previous.id, cursorAt: caret)
            markDirty()
        }
    }

    func toggleChecklist(blockID: UUID) {
        guard readOnlyNoteKey == nil,
            !saveCoordinator.isNativeOwned(documentID: documentID),
            !saveCoordinator.hasCheckpointedCreate(forServerID: documentID),
            !((availability.isOffline || loadFailedOffline) && isNativeBaselineRequiredOffline)
        else { return }
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID),
            case .checklistItem(let checked) = blocks[index].kind
        else { return }
        blocks[index].kind = .checklistItem(checked: !checked)
        markDirty()
    }

    func convertBlock(blockID: UUID, to kind: BlockKind) {
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID) else { return }
        // An image's or attachment's data lives in its kind's associated values;
        // converting would silently destroy it, so leaves are never converted.
        if case .image = blocks[index].kind { return }
        if case .attachment = blocks[index].kind { return }
        let wasNestedLeaf = blocks[index].indent > 0 && blockNestsAsLeaf(blocks[index])
        if blocks[index].kind == kind {
            blocks[index].kind = .paragraph
        } else {
            blocks[index].kind = kind
            if kind == .divider {
                blocks[index].text = ""
            }
        }
        // A nested link line converted to a kind that cannot nest (a heading, a quote) steps
        // out past its siblings instead of flattening them; a list kind keeps its level.
        if wasNestedLeaf { detachBlocksThatNoLongerNest([blockID]) }
        markDirty()
    }

    /// Moves a block so it ends up at `destination` in the final array (clamped).
    ///
    /// The block keeps its id, so its input row and any focus survive the move.
    /// A move is an ordinary edit: the full-overwrite save serializes the new
    /// order, and the live write path sends it as `BlockNoteWrite`'s coarse
    /// delete + re-insert.
    ///
    /// A nestable leaf (`blockNestsAsLeaf`) also picks its level where it lands
    /// (`movedLeafIndent`): dropped among a list item's nested children it joins
    /// them, and it otherwise keeps the level it had wherever the block above
    /// still allows it — so a flat photo moved within flat content stays flat.
    /// `indent` overrides that choice (for a drop that states its own level),
    /// clamped into what the landing position allows.
    func moveBlock(blockID: UUID, to destination: Int, indent: Int? = nil) {
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID), !blocks.isEmpty else { return }
        let target = min(max(destination, 0), blocks.count - 1)
        let originalIndent = blocks[index].indent
        var moved = blocks
        if target != index {
            let block = moved.remove(at: index)
            moved.insert(block, at: target)
        }
        if let landed = movedLeafIndent(at: target, in: moved, originalIndent: originalIndent, requested: indent) {
            moved[target].indent = landed
        }
        guard target != index || moved[target].indent != blocks[index].indent else { return }
        blocks = moved
        markDirty()
    }

    func insertBlock(after blockID: UUID?, kind: BlockKind) {
        liveWrite?.prepareForLocalEdit()
        var newBlock = EditorBlock(kind: kind)
        let insertionIndex: Int
        if let blockID, let index = blockIndex(blockID) {
            insertionIndex = index + 1
            // A list item inserted under a nested one joins it at its level.
            if isListKind(kind), isListKind(blocks[index].kind) {
                newBlock.indent = blocks[index].indent
            }
        } else {
            insertionIndex = blocks.count
        }
        blocks.insert(newBlock, at: insertionIndex)
        if kind != .divider {
            focusBlock(newBlock.id, cursorAt: 0)
        }
        markDirty()
    }

    // MARK: - List nesting

    /// Nests a list item (and its children) one level under the item above.
    ///
    /// Returns whether the block is a list item at all — not whether it moved —
    /// so the Tab key is consumed on every list item, including one already as
    /// deep as it can go, and only types a tab character elsewhere.
    @discardableResult
    func indentListItem(blockID: UUID) -> Bool {
        shiftListItem(blockID: blockID, by: 1)
    }

    /// Moves a nested list item (and its children) one level out. Returns
    /// whether the block is a list item, as `indentListItem` does.
    @discardableResult
    func outdentListItem(blockID: UUID) -> Bool {
        shiftListItem(blockID: blockID, by: -1)
    }

    /// Whether the formatting bar's Indent applies to the focused block.
    var canIndentFocusedBlock: Bool {
        guard let focusedBlockID, let index = blockIndex(focusedBlockID) else { return false }
        return canIndentListItem(at: index, in: blocks)
    }

    /// Whether the formatting bar's Outdent applies to the focused block.
    var canOutdentFocusedBlock: Bool {
        guard let focusedBlockID, let index = blockIndex(focusedBlockID) else { return false }
        return canOutdentListItem(at: index, in: blocks)
    }

    /// Whether the focused block is a list item — the formatting bar shows its
    /// Indent and Outdent buttons only then.
    var focusedBlockIsListItem: Bool {
        guard let focusedBlockID, let index = blockIndex(focusedBlockID) else { return false }
        return isListKind(blocks[index].kind)
    }

    private func shiftListItem(blockID: UUID, by delta: Int) -> Bool {
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID), isListKind(blocks[index].kind) else { return false }
        guard let shifted = shiftingListItem(at: index, by: delta, in: blocks) else { return true }
        blocks = shifted
        markDirty()
        return true
    }

    /// Nests an image, attachment or link line one level under the list item
    /// above it (`indentingLeaf`). Returns whether anything changed.
    @discardableResult
    func indentLeaf(blockID: UUID) -> Bool {
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID), let shifted = indentingLeaf(at: index, in: blocks) else {
            return false
        }
        blocks = shifted
        markDirty()
        return true
    }

    /// Moves a nested image, attachment or link line one level out
    /// (`outdentingLeaf`) — past its later siblings when they would otherwise
    /// lose their parent. Returns whether anything changed.
    @discardableResult
    func outdentLeaf(blockID: UUID) -> Bool {
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID), let shifted = outdentingLeaf(at: index, in: blocks) else {
            return false
        }
        blocks = shifted
        markDirty()
        return true
    }

    // MARK: - Formatting bar actions

    /// Wraps (or unwraps) the current selection in an inline markdown marker.
    /// With no selection, inserts a marker pair and places the caret between.
    func applyInlineMarker(_ marker: String) {
        liveWrite?.prepareForLocalEdit()
        guard let focusedBlockID, let index = blockIndex(focusedBlockID) else { return }
        switch blocks[index].kind {
        case .codeBlock, .unknown, .divider, .image, .attachment:
            return
        default:
            break
        }
        let range = selection ?? NSRange(location: (blocks[index].text as NSString).length, length: 0)
        let result = wrapInlineMarker(text: blocks[index].text, range: range, marker: marker)
        blocks[index].text = result.text
        cursorRequest = CursorRequest(
            blockID: focusedBlockID, offset: result.selection.location, length: result.selection.length)
        selection = result.selection
        detachBlocksThatNoLongerNest([focusedBlockID])
        markDirty()
    }

    /// A tap on a family button (list, quote/code): toggles the default kind — see
    /// `blockKindAfterTapping`.
    func tapFormat<Format: FormattingBarFormat>(_ format: Format) {
        liveWrite?.prepareForLocalEdit()
        guard let focusedBlockID, let index = blockIndex(focusedBlockID) else { return }
        // Never equal to the current kind (a block already in the format's family member
        // goes to `.paragraph`, anything else to that member), so `convertBlock`'s
        // exact-match toggle cannot fire here.
        convertBlock(blockID: focusedBlockID, to: blockKindAfterTapping(format, current: blocks[index].kind))
    }

    /// A pick from a family button's long-press choices. Unlike a tap (`tapFormat`,
    /// which toggles), choosing the kind the block already has leaves it alone — see
    /// `blockKindAfterChoosing`.
    func chooseFormat<Format: FormattingBarFormat>(_ format: Format) {
        liveWrite?.prepareForLocalEdit()
        guard let focusedBlockID, let index = blockIndex(focusedBlockID),
            let kind = blockKindAfterChoosing(format, current: blocks[index].kind)
        else { return }
        convertBlock(blockID: focusedBlockID, to: kind)
    }

    /// The text-style button: wraps the selection in the style's marker, or opens the
    /// link editor for a link.
    func applyTextStyle(_ style: TextStyleFormat) {
        if let marker = style.inlineMarker {
            applyInlineMarker(marker)
        } else {
            beginLinkEditing()
        }
    }

    // MARK: - Links

    /// Whether the link button can act: a focused block whose text is read as
    /// inline markdown. A code block's text is literal, so a link written into
    /// it would never become one.
    var canEditLink: Bool {
        guard hasLoadedContent, mode == .blocks, let focusedBlockID, let index = blockIndex(focusedBlockID) else {
            return false
        }
        return rendersInlineMarkdown(blocks[index].kind)
    }

    /// The link button. Retargets the link under the caret if there is one,
    /// otherwise creates one from the selection (whose text becomes the label).
    func beginLinkEditing() {
        liveWrite?.prepareForLocalEdit()
        guard canEditLink, let focusedBlockID, let index = blockIndex(focusedBlockID) else { return }
        let text = blocks[index].text
        let source = text as NSString
        var range = selection ?? NSRange(location: source.length, length: 0)
        range.location = min(max(0, range.location), source.length)
        range.length = min(max(0, range.length), source.length - range.location)

        if let span = linkSpan(in: text, containing: range.location) {
            beginLinkEditing(blockID: focusedBlockID, span: span)
            return
        }
        linkEditor = LinkEditorRequest(
            blockID: focusedBlockID,
            span: nil,
            label: source.substring(with: range),
            url: "",
            range: range
        )
    }

    /// A tap on a link's label.
    func beginLinkEditing(blockID: UUID, span: InlineLinkSpan) {
        liveWrite?.prepareForLocalEdit()
        guard hasLoadedContent, blockIndex(blockID) != nil else { return }
        linkEditor = LinkEditorRequest(
            blockID: blockID, span: span, label: span.label, url: span.url, range: span.range)
    }

    func cancelLinkEditing() {
        linkEditor = nil
    }

    /// Writes the link into the block's markdown. Returns false — leaving the
    /// sheet open for correction — when the destination cannot be embedded
    /// safely; `sanitizedLinkURL` explains which spellings those are. An empty
    /// label falls back to the destination, since `[](url)` is not a link.
    @discardableResult
    func commitLinkEditing(label: String, url: String) -> Bool {
        liveWrite?.prepareForLocalEdit()
        guard let request = linkEditor, let index = blockIndex(request.blockID) else { return false }
        guard let safeURL = sanitizedLinkURL(url) else { return false }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = trimmedLabel.isEmpty ? safeURL : trimmedLabel

        let text = blocks[index].text
        // Re-locate the span: the sheet is async, and the block's text may have
        // been replaced underneath it by a revalidation. A stale range would
        // splice the link into the middle of unrelated words.
        let edit: MarkdownLinkEdit
        if let span = request.span {
            guard let current = linkSpan(in: text, containing: span.range.location), current == span else {
                linkEditor = nil
                return false
            }
            edit = replaceMarkdownLink(in: text, span: current, label: finalLabel, url: safeURL)
        } else {
            guard NSMaxRange(request.range) <= (text as NSString).length else {
                linkEditor = nil
                return false
            }
            edit = insertMarkdownLink(in: text, range: request.range, label: finalLabel, url: safeURL)
        }

        linkEditor = nil
        blocks[index].text = edit.text
        cursorRequest = CursorRequest(blockID: request.blockID, offset: edit.selection.location)
        selection = edit.selection
        detachBlocksThatNoLongerNest([request.blockID])
        markDirty()
        return true
    }

    /// "Remove link" — keeps the label, drops the syntax.
    func removeLink(blockID: UUID, span: InlineLinkSpan) {
        liveWrite?.prepareForLocalEdit()
        guard let index = blockIndex(blockID) else { return }
        let text = blocks[index].text
        guard let current = linkSpan(in: text, containing: span.range.location), current == span else { return }
        let edit = removeMarkdownLink(in: text, span: current)
        blocks[index].text = edit.text
        cursorRequest = CursorRequest(blockID: blockID, offset: edit.selection.location)
        selection = edit.selection
        detachBlocksThatNoLongerNest([blockID])
        markDirty()
    }

    // MARK: - Page links (the `[[` picker)

    /// The host a picked page's link names — the one `isDocumentLink` checks, derived from
    /// `serverOrigin` exactly as both editor surfaces derive it, so the inserted link is
    /// drawn as a page chip. Empty (no origin) offers no picker at all.
    private var pageLinkServerHost: String {
        documentLinkHost(forOrigin: serverOrigin)
    }

    /// The focused block's `[[` search, when the picker may show for it: editing, a
    /// collapsed caret in a block whose text is read as inline markdown (a `[[` in a code
    /// block is literal), no input-method composition in progress there, the slash menu not
    /// up, and not dismissed.
    private var activePageLink: (blockID: UUID, trigger: PageLinkTrigger)? {
        guard mode == .blocks, hasLoadedContent, slashQueryText == nil, let focusedBlockID,
            markedTextBlockID != focusedBlockID,
            let index = blockIndex(focusedBlockID), rendersInlineMarkdown(blocks[index].kind),
            let selection, selection.length == 0,
            let trigger = pageLinkTrigger(in: blocks[index].text, caret: selection.location)
        else { return nil }
        guard dismissedPageLink != PageLinkSessionKey(blockID: focusedBlockID, anchor: trigger.anchor) else {
            return nil
        }
        return (blockID: focusedBlockID, trigger: trigger)
    }

    /// What the "Link a page" card shows, or nil when it is not up.
    ///
    /// Offline by construction: the candidates are what this device already knows — this
    /// document's `subpages`, Home's cached lists written for the signed-in account, and the
    /// cached children of those pages (see `pageLinkCandidates`) — so no request is made and
    /// the picker works the same with no network. Documents that only
    /// exist on this device (a pending create, whose id is re-keyed when it syncs) and ones
    /// queued for deletion are never offered, and neither is this document itself.
    ///
    /// A query that has grown a space and matches nothing closes the card: the user is
    /// writing literal brackets, not searching.
    var pageLinkPicker: PageLinkPickerState? {
        guard !pageLinkServerHost.isEmpty, let active = activePageLink else { return nil }
        let key = PageLinkSessionKey(blockID: active.blockID, anchor: active.trigger.anchor)
        let query = active.trigger.query
        let matches = rankedPageLinkCandidates(
            query: query, documents: pageLinkCandidates(for: key), excluding: documentID)
        if matches.isEmpty, query.contains(where: \.isWhitespace) { return nil }
        let index = pageLinkHighlight.flatMap { $0.key == key && $0.query == query ? $0.index : nil } ?? 0
        return PageLinkPickerState(
            query: query, matches: matches, highlightedIndex: min(max(0, index), max(0, matches.count - 1)))
    }

    /// Replaces the open `[[query` with a link to `document` and puts the caret after it.
    func selectPageLink(_ document: Document) {
        liveWrite?.prepareForLocalEdit()
        guard let active = activePageLink, let index = blockIndex(active.blockID),
            let edit = pageLinkInsertion(
                in: blocks[index].text, trigger: active.trigger, document: document, serverHost: pageLinkServerHost)
        else { return }
        blocks[index].text = edit.text
        pageLinkHighlight = nil
        pageLinkCandidateMemo = nil
        focusBlock(active.blockID, cursorAt: edit.selection.location)
        detachBlocksThatNoLongerNest([active.blockID])
        markDirty()
    }

    /// Return while the picker is up in `blockID` inserts the highlighted page instead of
    /// splitting the block. False — let Return split as usual — when there is no picker or
    /// nothing in it to pick.
    @discardableResult
    func commitHighlightedPageLink(in blockID: UUID) -> Bool {
        guard activePageLink?.blockID == blockID, let document = pageLinkPicker?.highlighted else { return false }
        selectPageLink(document)
        return true
    }

    /// Whether `blockID`'s text view should claim `key` ahead of its usual behaviour. Escape
    /// is claimed whenever the card is up; Up and Down only while it has a row to move to, so
    /// in the "No matching pages" state they still move the caret between lines.
    func claimsPageLinkPickerKey(_ key: PageLinkPickerKey, in blockID: UUID) -> Bool {
        guard activePageLink?.blockID == blockID, let picker = pageLinkPicker else { return false }
        return pageLinkPickerClaims(key, matchCount: picker.matches.count)
    }

    /// What a text view reports about input-method composition: whether `blockID`'s buffer
    /// holds marked (uncommitted) text right now. See `markedTextBlockID`.
    func noteMarkedText(_ isMarked: Bool, in blockID: UUID) {
        if isMarked {
            if markedTextBlockID != blockID { markedTextBlockID = blockID }
        } else if markedTextBlockID == blockID {
            markedTextBlockID = nil
            // A commit through `textViewDidChange` reports the characters right after this, in the
            // same call, and publishes them. A selection-only unmark has no such event: settle on
            // the next main-actor turn, once that has had its chance.
            if compositionBaseText?.id == blockID {
                Task { [weak self] in self?.settleComposition() }
            }
        }
    }

    /// Up and Down move the highlight (wrapping); Escape closes the picker for this `[[`.
    func handlePageLinkPickerKey(_ key: PageLinkPickerKey) {
        guard let active = activePageLink, let picker = pageLinkPicker else { return }
        let sessionKey = PageLinkSessionKey(blockID: active.blockID, anchor: active.trigger.anchor)
        switch key {
        case .escape:
            dismissedPageLink = sessionKey
            pageLinkHighlight = nil
        case .up, .down:
            guard !picker.matches.isEmpty else { return }
            pageLinkHighlight = PageLinkHighlight(
                key: sessionKey, query: picker.query,
                index: movedPageLinkHighlight(picker.highlightedIndex, by: key, count: picker.matches.count))
        }
    }

    /// Only documents this account is known to see. Neither metadata cache is cleared on
    /// sign-out and the children cache is not scoped by account or server, so reading them
    /// wholesale would offer the previous user's page titles to the next one — and picking one
    /// would write that title, and a link that dangles, into this account's document.
    ///
    /// What is vouched for: `subpages` (this document's own level); Home's cached lists, but
    /// only those a fetch for the signed-in account wrote (`documents(fetchedFor:)` — none when
    /// the account is not known yet); and the cached children of exactly those parents plus
    /// this document. A children list under any other parent is never read.
    private func pageLinkCandidates(for key: PageLinkSessionKey) -> [Document] {
        let cached: [Document]
        if let memo = pageLinkCandidateMemo, memo.key == key {
            cached = memo.documents
        } else {
            cached = accountScopedCachedDocuments()
            pageLinkCandidateMemo = PageLinkCandidateMemo(key: key, documents: cached)
        }
        return filterAvailablePageLinkCandidates(cached: cached)
    }

    /// Account-scoped page candidates (`subpages`, signed-in Home lists, and their
    /// cached children) for the native `[[` and slash `"Link a page"` pickers,
    /// excluding this document and pending creates/deletes.
    func nativePageLinkCandidates() -> [Document] {
        filterAvailablePageLinkCandidates(cached: accountScopedCachedDocuments()).filter { $0.id != documentID }
    }

    private func accountScopedCachedDocuments() -> [Document] {
        let homeLists = signedInUser.userID.map { listCache.documents(fetchedFor: $0) } ?? []
        let parents = Set([documentID] + (subpages ?? []).map(\.id) + homeLists.map(\.id))
        return homeLists + childrenCache.children(ofParents: parents)
    }

    private func filterAvailablePageLinkCandidates(cached: [Document]) -> [Document] {
        // `subpages` is live state, so it is merged on every read rather than memoized, and
        // first: it is the freshest copy of the documents it holds.
        return ((subpages ?? []) + cached).filter {
            !saveCoordinator.isPendingCreate(documentID: $0.id) && !saveCoordinator.isPendingDelete(documentID: $0.id)
        }
    }

    /// Primes an in-memory title for a page picked in the native `[[` or slash
    /// picker under the signed-in owner so its chip renders immediately without
    /// leaking across accounts.
    func recordNativeDocumentTitle(_ title: String, for targetID: UUID) {
        guard let ownerUserID = signedInUser.userID,
            let safeTitle = NativeInlineObject.clippedNonEmptyDisplayText(title)
        else { return }
        recordedNativeDocumentTitles[ownerUserID, default: [:]][targetID] = safeTitle
    }

    /// Cached title for a linked document within this account's known scope
    /// (current document, subpages, signed-in Home lists, and their cached children).
    func cachedDocumentTitle(for targetID: UUID) -> String? {
        if targetID == documentID { return title.isEmpty ? nil : title }
        if let subpage = subpages?.first(where: { $0.id == targetID }),
            let title = subpage.title, !title.isEmpty
        {
            return title
        }
        let homeLists = signedInUser.userID.map { listCache.documents(fetchedFor: $0) } ?? []
        if let listed = homeLists.first(where: { $0.id == targetID }),
            let title = listed.title, !title.isEmpty
        {
            return title
        }
        let parents = Set([documentID] + (subpages ?? []).map(\.id) + homeLists.map(\.id))
        if let child = childrenCache.children(ofParents: parents).first(where: { $0.id == targetID }),
            let title = child.title, !title.isEmpty
        {
            return title
        }
        if let ownerUserID = signedInUser.userID,
            let recorded = recordedNativeDocumentTitles[ownerUserID]?[targetID],
            !recorded.isEmpty
        {
            return recorded
        }
        return nil
    }

    /// Inserts a divider below the focused block (or at the end), keeping an
    /// editable paragraph after it.
    func insertDividerBelowFocused() {
        liveWrite?.prepareForLocalEdit()
        let anchorID = focusedBlockID ?? blocks.last?.id
        let insertionIndex: Int
        if let anchorID, let index = blockIndex(anchorID) {
            insertionIndex = index + 1
        } else {
            insertionIndex = blocks.count
        }
        let divider = EditorBlock(kind: .divider)
        blocks.insert(divider, at: insertionIndex)
        if insertionIndex == blocks.count - 1 {
            let paragraph = EditorBlock(kind: .paragraph)
            blocks.insert(paragraph, at: insertionIndex + 1)
            focusBlock(paragraph.id, cursorAt: 0)
        }
        markDirty()
    }

    /// Re-derives an open slash menu from the caret: moving it past a space, or in front of the
    /// "/", closes the menu. It never opens one (typing does) and ignores a caret beyond the
    /// model's text, which is a report that arrives ahead of the edit it belongs to.
    func refreshSlashQuery() {
        guard slashQueryText != nil, let focusedBlockID, let index = blockIndex(focusedBlockID),
            let caret = selection?.location, caret <= (blocks[index].text as NSString).length
        else { return }
        slashQueryText = slashQuery(text: blocks[index].text, kind: blocks[index].kind, caret: caret)
    }

    /// Applies a block type chosen from the slash menu to the focused block,
    /// consuming only the "/query" token: text after the caret stays (with its inline
    /// markdown), and the caret lands at its start.
    func applySlashSelection(_ item: SlashMenuItem) {
        liveWrite?.prepareForLocalEdit()
        guard let focusedBlockID, let index = blockIndex(focusedBlockID) else { return }
        // The uploading items can decline: while an upload is in flight the
        // picker won't open. Bail out *before* consuming the typed "/photo" or
        // "/file", or the selection would silently eat what the user typed and
        // do nothing.
        if case .insertPhoto = item.action, !canInsertPhoto { return }
        if case .insertAttachment = item.action, !canInsertAttachment { return }
        // The classic editor has no toggle block (the native menu's item only).
        if case .toggle = item.action { return }
        if case .columns = item.action { return }
        if case .media = item.action { return }
        if case .source = item.action { return }
        if case .inlineMath = item.action { return }
        if case .linkPage = item.action { return }
        let text = blocks[index].text
        let tokenEnd =
            slashTokenLength(text: text, kind: blocks[index].kind, caret: selection?.location)
            ?? slashTokenLength(text: text, kind: blocks[index].kind) ?? 0
        let kept = (text as NSString).substring(from: tokenEnd)
        blocks[index].text = kept
        slashQueryText = nil
        switch item.action {
        case .convert(.divider):
            if kept.isEmpty {
                blocks[index].kind = .divider
                let newBlock = EditorBlock(kind: .paragraph)
                blocks.insert(newBlock, at: index + 1)
                focusBlock(newBlock.id, cursorAt: 0)
            } else {
                // A divider block holds no text: put it above the paragraph that keeps it.
                blocks.insert(EditorBlock(kind: .divider), at: index)
                focusBlock(focusedBlockID, cursorAt: 0)
            }
        case .convert(let kind):
            blocks[index].kind = kind
            focusBlock(focusedBlockID, cursorAt: 0)
        case .insertPhoto:
            // The block stays a paragraph (empty, unless text followed the token);
            // `insertImageBlock` replaces an empty one in place once the upload succeeds
            // (and leaves it alone if it doesn't, so a failed pick never strands a
            // placeholder), and inserts after one that kept text.
            focusBlock(focusedBlockID, cursorAt: 0)
            requestPhotoInsertion()
        case .insertAttachment:
            // Same contract as photo: `insertAttachmentBlock` acts on success only.
            focusBlock(focusedBlockID, cursorAt: 0)
            requestAttachmentInsertion()
        case .toggle, .columns, .media, .source, .inlineMath, .linkPage:
            break
        }
        markDirty()
    }

    // MARK: - Photo insertion

    /// Editing may only begin once content has loaded, and one upload at a time.
    /// Both photo entry points share this gate.
    /// One upload at a time, whichever kind: both funnel through the same
    /// `isUploading*` banner and the same insert-verification path, and a second
    /// concurrent insert would race the first one's block placement.
    var canInsertPhoto: Bool { hasLoadedContent && !isUploadingPhoto && !isUploadingAttachment }

    /// A local document has no server id to upload against (the POST would 404), so File is refused here
    /// as a backstop to the entry points' own gating — see `SlashMenuAction.requiresImmediateUpload`.
    var canInsertAttachment: Bool {
        hasLoadedContent && !isUploadingPhoto && !isUploadingAttachment && !isLocalDocument
    }

    /// Entry point for both the formatting-bar button and the slash-menu item.
    func requestPhotoInsertion() {
        guard canInsertPhoto else { return }
        isPhotoPickerPresented = true
    }

    /// Runs the picked photo through prepare → upload → readiness poll and inserts the
    /// resulting `.image` block — or, when the upload cannot happen now, queues the photo on
    /// this device and inserts a placeholder the replay resolves later.
    ///
    /// A cancelled pick (`nil` data) is a silent no-op. The three routes:
    ///
    /// - **Offline, or a document the server has never seen** — queue directly. Attempting the
    ///   POST would fail by construction: a client-minted id 404s, and a 404 is not retryable.
    /// - **A transient failure** (offline mid-upload, 5xx, rate limit) — fall back to the queue,
    ///   mirroring what Home's create button does with a create it cannot land.
    /// - **Anything else** — the server rejected this photo on its merits, or the session
    ///   expired. Friendly copy, nothing inserted, exactly as before.
    ///
    /// `isOffline` comes from the view's current path/Work Offline availability:
    /// it selects a **path**, never durability. Every route ends with the
    /// photo either in the document or reported — none of them can silently drop it.
    func insertPhoto(isOffline: Bool = false, loadingData: @Sendable () async throws -> Data?) async {
        guard canInsertPhoto else { return }
        // Clear a previous failure's copy, like every other async intent method —
        // otherwise a successful retry leaves the red banner on screen.
        clearError()
        isUploadingPhoto = true
        defer { isUploadingPhoto = false }
        // Held outside the `do` so the retryable catch can queue the very bytes the upload
        // failed to send, rather than asking the picker for them again.
        var preparedData: Data?
        do {
            guard let originalData = try await loadingData() else { return }
            // Decoding a 48 MP HEIC and re-encoding it must not block the main
            // thread (the uploading spinner would freeze). `preparedJPEGData` is a
            // pure function over Sendable values, so it can run anywhere.
            let prepared = await Task.detached(priority: .userInitiated) {
                preparedJPEGData(from: originalData)
            }.value
            guard let jpegData = prepared else {
                reportPhotoFailure()
                return
            }
            preparedData = jpegData
            // No point attempting an upload that cannot land: offline it fails, and for a
            // document the server has never seen it 404s at an id only this device knows.
            if isOffline || isLocalDocument {
                queuePendingPhoto(jpegData)
                return
            }
            let mediaCheckPath = try await client.uploadAttachment(
                documentID: documentID, fileName: "photo.jpg", contentType: "image/jpeg", data: jpegData)
            guard let urlString = await readyMediaURLString(fromMediaCheckPath: mediaCheckPath) else {
                reportPhotoFailure()
                return
            }
            insertImageBlock(url: urlString)
        } catch let error as DocsAPIError where retryableSaveFailure(error) {
            // The network went away, or the server is briefly unwell. The photo is already
            // prepared and the replay exists to send it — losing it here would be gratuitous.
            guard let jpegData = preparedData else {
                reportPhotoFailure()
                return
            }
            queuePendingPhoto(jpegData)
        } catch {
            reportPhotoFailure()
        }
    }

    /// The document can go away mid-upload (404 revalidation, or a delete). Its
    /// terminal message must not be masked by copy inviting a retry that the now
    /// disabled button can't perform.
    /// Store the prepared photo on this device and put a placeholder in the document for the
    /// replay to resolve.
    ///
    /// **The live-editing guard is the load-bearing line here**, and it has to sit *before* the
    /// insert rather than after. `insertImageBlock` calls `markDirty()`, whose first act is to
    /// forward the edit to the live bridge and return **without enqueuing** — so with a live
    /// session engaged the placeholder would be broadcast straight to peers and never become a
    /// save for the coordinator's gates to hold. `canEngageLiveWrite` cannot catch it either:
    /// `YBlockProjection` models any string url, so a placeholder block is `isFullyModeled`.
    /// Refusing here is what keeps the placeholder a purely local artefact.
    ///
    /// A `nil` delegate — every screen without a live session, and every existing test — reads
    /// false, so this is the ordinary path.
    private func queuePendingPhoto(_ jpegData: Data) {
        liveWrite?.prepareForLocalEdit()
        guard hasLoadedContent, !isDocumentDiscarded else { return }
        guard liveWrite?.isHandlingLocalEditsLive != true else {
            reportPhotoFailure()
            return
        }
        // The replay needs to know whose photo this is: records survive sign-out, and origin
        // identifies the server rather than the account.
        guard let ownerUserID = signedInUser.userID else {
            reportPhotoFailure()
            return
        }
        guard
            let placeholderURL = saveCoordinator.queuePendingAttachment(
                documentID: documentID, ownerUserID: ownerUserID, jpegData: jpegData)
        else {
            reportPhotoFailure()
            return
        }
        // A fenced code block can swallow the inserted line whole, in which case the document
        // never gained an image and the record we just minted names nothing. Drop it rather
        // than leave a photo on disk that no pass will ever collect against a real reference.
        guard insertImageBlock(url: placeholderURL) else {
            saveCoordinator.discardPendingAttachment(
                localID: pendingAttachmentID(fromPlaceholderURL: placeholderURL) ?? UUID())
            return
        }
    }

    /// Called by the save coordinator in the **same turn** it rewrites the stored draft, so this
    /// screen's in-memory copy can never reintroduce a placeholder the replay has just resolved.
    ///
    /// Rewrites the block's kind in place, keeping `EditorBlock.id`: the live-editing diff is
    /// keyed on those ids, and re-minting one would read as a whole-block replace. Deliberately
    /// does **not** call `markDirty` — the draft already holds the resolved URL, so dirtying
    /// would enqueue a save that says nothing new.
    func adoptResolvedAttachmentURL(placeholder: String, resolved: String) {
        liveWrite?.prepareForLocalEdit()
        guard let localID = pendingAttachmentID(fromPlaceholderURL: placeholder) else { return }
        for index in blocks.indices {
            guard case .image(let alt, let url) = blocks[index].kind,
                pendingAttachmentID(fromPlaceholderURL: url) == localID
            else { continue }
            blocks[index].kind = .image(alt: alt, url: resolved)
        }
        rawMarkdown = markdownRewritingPendingAttachment(rawMarkdown, localID: localID, resolvedURL: resolved)
        savedMarkdown = markdownRewritingPendingAttachment(savedMarkdown, localID: localID, resolvedURL: resolved)
        // The comparison basis for `serverChanged(fetched:)`. Left stale, the next revalidation
        // reads the replay's own push as a remote edit — a spurious "Document updated" banner
        // mid-edit, or a needless `install()` that re-identifies the block and drops the caret.
        displayedSourceMarkdown = markdownRewritingPendingAttachment(
            displayedSourceMarkdown, localID: localID, resolvedURL: resolved)
    }

    /// What the image leaf should render for a queued photo.
    func pendingAttachmentDisplay(forPlaceholderURL url: String) -> PendingAttachmentDisplay? {
        guard let localID = pendingAttachmentID(fromPlaceholderURL: url) else { return nil }
        // Reading the version is what makes this recompute when the replay advances a record.
        _ = saveCoordinator.pendingAttachmentsVersion
        guard let record = saveCoordinator.pendingAttachment(localID: localID) else { return .missing }
        // **An unknown session is not another account's session**, and collapsing the two here
        // is destructive: `.missing` says the photo is gone and offers Remove, which deletes the
        // only copy of it in existence. `SessionStore.noteSessionCookiesReplaced` leaves the
        // identity nil for as long as it takes to re-learn — a window this editor cannot end
        // from its own UI — so with the two collapsed, a user whose re-login confirmation
        // merely blipped is told their queued photo is gone, over bytes sitting on disk, and
        // handed the button that really does destroy them. `isAttachmentReplayable` refuses to
        // collect an unattributable record for precisely this reason; the UI must not
        // contradict it.
        //
        // The bytes are re-checked here rather than after the owner test, because `.unattributable`
        // *claims* they are on disk — it is the whole reason it withholds Remove. A record whose
        // file is genuinely gone is `.missing` whatever the session knows: there is nothing left
        // to lose, and Remove is then the correct affordance rather than a destructive one, since
        // it is the only way to clear the hold the orphaned placeholder still has on this
        // document's saves.
        guard let currentUserID = signedInUser.userID else {
            return cachedAttachmentData(localID: localID) == nil ? .missing : .unattributable
        }
        guard let owner = record.ownerUserID, owner == currentUserID else {
            // Genuinely another account's — nothing here can resolve it, and showing one user's
            // photo inside another's session would be a disclosure.
            return .missing
        }
        guard let data = cachedAttachmentData(localID: localID) else { return .missing }
        return record.failedAt == nil ? .pending(data) : .failed(data)
    }

    /// Memoized, because this is read from a view body: every keystroke re-evaluates the row,
    /// and `pendingAttachmentData` is an uncached `Data(contentsOf:)` over a JPEG. Keyed on the
    /// store's version so a resolved or discarded record drops out.
    private func cachedAttachmentData(localID: UUID) -> Data? {
        let version = saveCoordinator.pendingAttachmentsVersion
        if attachmentDataCacheVersion != version {
            attachmentDataCacheVersion = version
            attachmentDataCache = [:]
        }
        if let cached = attachmentDataCache[localID] { return cached }
        let data = saveCoordinator.pendingAttachmentData(localID: localID)
        attachmentDataCache[localID] = data
        return data
    }

    func retryPendingAttachment(placeholderURL: String) {
        guard let localID = pendingAttachmentID(fromPlaceholderURL: placeholderURL) else { return }
        saveCoordinator.retryPendingAttachment(localID: localID)
    }

    /// Remove a queued photo's block and its record together.
    ///
    /// **Both representations have to lose it, not just `blocks`.** In reading mode
    /// `currentMarkdown()` is `rawMarkdown` — the authoritative source `insertImageBlock`'s own
    /// reading branch maintains — so dropping the block alone leaves the placeholder in the body
    /// that gets saved. The flush would then see no change, write no draft, and the record would
    /// be discarded anyway: the document's saves parked forever on a placeholder nothing can
    /// resolve, with no image left on screen to offer Remove. That is the exact wedge this
    /// button exists to clear.
    ///
    /// The record goes **last**, and only once the body provably no longer names it — the record
    /// is what makes the placeholder resolvable, so it must outlive any state that still refers
    /// to one.
    func removePendingAttachment(blockID: UUID) {
        liveWrite?.prepareForLocalEdit()
        guard let index = blocks.firstIndex(where: { $0.id == blockID }) else { return }
        guard case .image(_, let url) = blocks[index].kind,
            let localID = pendingAttachmentID(fromPlaceholderURL: url)
        else { return }
        blocks.remove(at: index)
        rawMarkdown = markdownRemovingPendingAttachment(rawMarkdown, localID: localID)
        markDirty()
        flushPendingChanges()
        // If anything still names it, keep the record: a resolvable placeholder is recoverable,
        // an unresolvable one is not.
        guard !markdownReferencesPendingAttachment(currentMarkdown(), localID: localID) else { return }
        saveCoordinator.discardPendingAttachment(localID: localID)
    }

    private func reportPhotoFailure() {
        guard hasLoadedContent, !isDocumentDiscarded else { return }
        showError(Self.photoErrorKey)
    }

    /// Polls media-check until the attachment is ready and returns the absolute
    /// media URL to embed (matching what the web client persists). Falls back to
    /// the URL derived from the upload key if readiness can't be confirmed in
    /// time — the upload already succeeded, so the URL must never be lost.
    private func readyMediaURLString(fromMediaCheckPath path: String) async -> String? {
        await client.readyMediaURLString(
            fromMediaCheckPath: path,
            maxAttempts: Self.mediaCheckMaxAttempts,
            retryInterval: mediaCheckRetryInterval)
    }

    /// Mirrors the divider slash behavior: replace a focused empty paragraph in
    /// place, otherwise insert below the focused block, and always leave an
    /// editable paragraph after the image (an image is a non-editable leaf).
    ///
    /// The upload can outlive the editing session: neither Done nor a navigation
    /// pop cancels the picker's `Task`. **Every** path therefore persists
    /// immediately rather than through `markDirty`'s debounce, whose `autosaveTask`
    /// is owned by this view model — a pop releases the last strong reference, so
    /// the debounced `self?.flushPendingChanges()` no-ops and the finished upload
    /// is silently lost. A pop also leaves `mode` untouched (only `finishEditing`
    /// sets `.reading`), so this must not be keyed off the mode. Flushing enqueues
    /// on the app-scoped save coordinator, which owns its `Task`s precisely so
    /// navigating away can never cancel a save.
    /// Returns whether the document actually gained the image, so a caller that minted state
    /// for it (a queued photo's record) can drop that state rather than leave it naming nothing.
    @discardableResult
    private func insertImageBlock(url: String) -> Bool {
        liveWrite?.prepareForLocalEdit()
        // The document may have been deleted, or gone 404, while the photo was
        // uploading. Saving now would resurrect it — `discardPendingWork` has
        // already removed its draft, and `enqueue` would write a fresh one.
        guard hasLoadedContent, !isDocumentDiscarded else { return false }
        defer { flushPendingChanges() }

        // The session already ended (Done was tapped while the upload was in
        // flight). Append to the authoritative source — `blocks` may be a lossy
        // parse of it — rather than to a serialization that would rewrite what the
        // user actually wrote.
        if mode == .reading {
            let source = currentMarkdown()
            let appended = markdownAppendingImage(to: source, url: url)
            // A source whose tail is an unterminated code fence swallows anything
            // appended to it (`closesCodeFence` never matches a blank line), so the
            // image would render as literal code. Never rewrite the source to make
            // room, and never report success without producing an image.
            guard addsImage(to: source, after: appended, url: url) else {
                reportPhotoFailure()
                return false
            }
            rawMarkdown = appended
            // Append only the new image block rather than re-parsing the whole
            // document (`parseEditorBlocks(appended)`, as this used to do): a fresh
            // parse mints a brand-new `EditorBlock.id` for EVERY block, so a
            // subsequent live forward would diff the whole document as a delete-all
            // + reinsert and clobber a concurrent peer's edits. `markdownAppendingImage`
            // only ever adds a trailing, blank-line-separated image line, so appending
            // the equivalent block to the existing (id-stable) array reproduces exactly
            // what re-parsing `appended` would show, without disturbing any other
            // block's identity.
            blocks.append(EditorBlock(kind: .image(alt: "", url: url)))
            markDirty()
            return true
        }

        let image = EditorBlock(kind: .image(alt: "", url: url))
        let trailing = EditorBlock(kind: .paragraph)
        var updated = blocks
        if let focusedBlockID, let index = blockIndex(focusedBlockID) {
            if updated[index].kind == .paragraph, updated[index].text.isEmpty {
                updated[index] = image
                updated.insert(trailing, at: index + 1)
            } else {
                updated.insert(image, at: index + 1)
                updated.insert(trailing, at: index + 2)
            }
        } else {
            updated.append(image)
            updated.append(trailing)
        }
        // Blocks mode saves `serializeMarkdown(blocks)`, and `MarkdownYjs.encode`
        // re-parses exactly that — so a neighbouring paragraph holding a bare "```"
        // turns the serialized image line into code and the photo never reaches the
        // server, even though the editor still shows it. Verify against the *saved*
        // representation, not the block array.
        guard addsImage(to: currentMarkdown(), after: serializeMarkdown(updated), url: url) else {
            reportPhotoFailure()
            return false
        }
        blocks = updated
        focusBlock(trailing.id, cursorAt: 0)
        markDirty()
        return true
    }

    // MARK: - File attachments

    func requestAttachmentInsertion() {
        guard canInsertAttachment else { return }
        isAttachmentImporterPresented = true
    }

    /// Uploads a picked file and inserts a `.attachment` block on success only.
    ///
    /// Mirrors `insertPhoto` deliberately, including the parts that look
    /// defensive: a cancelled pick is a silent no-op (nil in, nothing out), no
    /// placeholder block is ever created, and the insert verifies against the
    /// *saved* markdown before it commits. The one addition is
    /// `AttachmentImportError.tooLarge`, which gets its own copy — "please try
    /// again" is useless advice for a file that will always be too big.
    func insertAttachment(loadingFile: @Sendable () async throws -> PreparedAttachmentFile?) async {
        guard canInsertAttachment else { return }
        clearError()
        isUploadingAttachment = true
        defer { isUploadingAttachment = false }
        do {
            guard let file = try await loadingFile() else { return }
            let mediaCheckPath = try await client.uploadAttachment(
                documentID: documentID, fileName: file.fileName, contentType: file.contentType, data: file.data)
            guard let urlString = await readyMediaURLString(fromMediaCheckPath: mediaCheckPath) else {
                reportAttachmentFailure()
                return
            }
            insertAttachmentBlock(name: file.fileName, url: urlString)
        } catch AttachmentImportError.tooLarge {
            reportAttachmentFailure(Self.fileTooLargeErrorKey)
        } catch {
            reportAttachmentFailure()
        }
    }

    private func reportAttachmentFailure(_ key: L10nKey? = nil) {
        guard hasLoadedContent, !isDocumentDiscarded else { return }
        showError(key ?? Self.fileErrorKey)
    }

    /// The block-placing twin of `insertImageBlock`, and it must stay one: every
    /// comment there about not resurrecting a deleted document, not re-parsing
    /// the whole document (which would re-mint every block id and make a live
    /// forward clobber a peer), and verifying against the saved representation
    /// applies here for the same reasons.
    private func insertAttachmentBlock(name: String, url: String) {
        liveWrite?.prepareForLocalEdit()
        guard hasLoadedContent, !isDocumentDiscarded else { return }
        defer { flushPendingChanges() }

        if mode == .reading {
            let source = currentMarkdown()
            let appended = markdownAppendingAttachment(to: source, name: name, url: url)
            guard addsAttachment(to: source, after: appended, url: url) else {
                reportAttachmentFailure()
                return
            }
            rawMarkdown = appended
            blocks.append(EditorBlock(kind: .attachment(name: name, url: url)))
            hasUnmodelableLocalEdit = true
            markDirty(forcesClassicPath: true)
            return
        }

        let attachment = EditorBlock(kind: .attachment(name: name, url: url))
        let trailing = EditorBlock(kind: .paragraph)
        var updated = blocks
        if let focusedBlockID, let index = blockIndex(focusedBlockID) {
            if updated[index].kind == .paragraph, updated[index].text.isEmpty {
                updated[index] = attachment
                updated.insert(trailing, at: index + 1)
            } else {
                updated.insert(attachment, at: index + 1)
                updated.insert(trailing, at: index + 2)
            }
        } else {
            updated.append(attachment)
            updated.append(trailing)
        }
        guard addsAttachment(to: currentMarkdown(), after: serializeMarkdown(updated), url: url) else {
            reportAttachmentFailure()
            return
        }
        blocks = updated
        focusBlock(trailing.id, cursorAt: 0)
        hasUnmodelableLocalEdit = true
        markDirty(forcesClassicPath: true)
    }

    /// Counts rather than asking `contains`, for the reason `addsImage` does.
    ///
    /// Note this only ever sees a *classified* parse: with no server origin the
    /// count is zero on both sides and the guard refuses, which is the loud
    /// failure a missing origin should produce.
    private func addsAttachment(to before: String, after: String, url: String) -> Bool {
        attachmentCount(in: after, url: url) > attachmentCount(in: before, url: url)
    }

    private func attachmentCount(in markdown: String, url: String) -> Int {
        parseEditorBlocks(markdown, serverOrigin: serverOrigin)
            .filter { block in
                if case .attachment(_, let blockURL) = block.kind { return blockURL == url }
                return false
            }
            .count
    }

    /// Appends a standalone, blank-line-separated attachment line. Same caveat as
    /// `markdownAppendingImage`: it does not *guarantee* an attachment block, so
    /// the caller must verify.
    private func markdownAppendingAttachment(to source: String, name: String, url: String) -> String {
        let line = "[\(name)](\(url))\n"
        guard !source.isEmpty else { return line }
        let endsWithNewline = source.utf8.last == 0x0A
        return source + (endsWithNewline ? "" : "\n") + "\n" + line
    }

    /// Whether the edit actually *added* an image. **Both** insertion paths
    /// (reading, blocks) must check this: neither may report success without
    /// producing an image. A fenced code block — open at the end of the source,
    /// wrapping the caret, or formed by a neighbouring block on serialization —
    /// swallows the image line whole.
    ///
    /// There were three until the Markdown source tab was removed (#52), which took the
    /// raw-markdown path and its own guard with it.
    ///
    /// Counts rather than asking `contains`: a document that already held a
    /// byte-identical `![](url)` would satisfy `contains` even when the new line was
    /// swallowed. Fresh attachment UUIDs make that unreachable today, but that is an
    /// invariant of the *server*, not of this function.
    private func addsImage(to before: String, after: String, url: String) -> Bool {
        imageCount(in: after, url: url) > imageCount(in: before, url: url)
    }

    private func imageCount(in markdown: String, url: String) -> Int {
        parseEditorBlocks(markdown, serverOrigin: serverOrigin).filter { $0.kind == .image(alt: "", url: url) }.count
    }

    /// Appends a standalone, blank-line-separated image line. That keeps it out of
    /// a trailing paragraph — but it does **not** guarantee an `.image` block: a
    /// source ending in an unterminated code fence swallows everything after it.
    /// The caller must verify the result rather than assume.
    private func markdownAppendingImage(to source: String, url: String) -> String {
        let imageLine = "![](\(url))\n"
        guard !source.isEmpty else { return imageLine }
        // Compare the trailing *byte*, not the trailing Character: Swift treats
        // "\r\n" as one extended grapheme cluster, so `hasSuffix("\n")` is false for
        // a CRLF-terminated source and we'd add a newline that is already there.
        let endsWithNewline = source.utf8.last == 0x0A
        return source + (endsWithNewline ? "" : "\n") + "\n" + imageLine
    }

    /// Tap on the empty canvas below the last block: reuse a trailing empty
    /// paragraph if there is one, otherwise append a new one.
    func appendParagraphAtEnd() {
        liveWrite?.prepareForLocalEdit()
        if let last = blocks.last, last.kind == .paragraph, last.text.isEmpty {
            focusBlock(last.id, cursorAt: 0)
            return
        }
        insertBlock(after: blocks.last?.id, kind: .paragraph)
    }

    func updateTitle(_ text: String) {
        liveWrite?.prepareForLocalEdit()
        guard title != text else { return }
        title = text
        markDirty()
    }

    // MARK: - Native title & shell metadata

    /// Authoritative title for native replica saves.
    var currentNativeTitle: String { title }

    /// Seeds native metadata (`title`, cached `subpages`, `lastSyncedAt`, `hasLocalCopy`, and
    /// initial `nativeServerBaseline`) on native open without invoking classic content loading.
    ///
    /// Precedence for the authoritative title:
    /// pending save -> stored draft -> coordinator's known server title -> cached content -> row title.
    func seedNativeMetadataIfNeeded(includeLocalDrafts: Bool = true) {
        if subpages == nil, let cachedChildren = childrenCache.children(for: documentID) {
            subpages = cachedChildren
        }
        hasLocalCopy = true
        let cached = contentCache.content(for: documentID)
        let currentUserID = signedInUser.userID
        let rawPending = saveCoordinator.pendingSave(documentID: documentID)
        let pendingSave: DocumentSaveCoordinator.PendingSave? =
            if includeLocalDrafts, let currentUserID,
                rawPending?.replicaRequest?.reference.scope.ownerUserID == currentUserID
            {
                rawPending
            } else {
                nil
            }
        let rawDraft = saveCoordinator.storedDraft(documentID: documentID)
        let storedDraft: PendingDraft? =
            if includeLocalDrafts, let currentUserID,
                rawDraft?.replica?.scope.ownerUserID == currentUserID
            {
                rawDraft
            } else {
                nil
            }
        if lastSyncedAt == nil, pendingSave == nil, storedDraft == nil {
            lastSyncedAt = cached?.syncedAt
        }
        if nativeServerBaseline == nil, let cached {
            nativeServerBaseline = DraftBaseline(
                serverUpdatedAt: cached.serverUpdatedAt, markdown: cached.markdown, title: cached.title)
        }
        if !hasPendingNativeTitleEdit,
            let seededTitle = pendingSave?.title
                ?? storedDraft?.title
                ?? saveCoordinator.knownServerTitle(documentID: documentID)
                ?? cached?.title
        {
            title = seededTitle
            savedTitle = seededTitle
        }
    }

    /// Seeds metadata (`title`, cached `subpages`, `hasLocalCopy`) for the read-only
    /// waiting-classic route from the waiting classic draft / queued save / checkpointed create
    /// without invoking classic content loading or weakening `seedNativeMetadataIfNeeded`.
    func seedWaitingClassicMetadataIfNeeded() {
        if subpages == nil, let cachedChildren = childrenCache.children(for: documentID) {
            subpages = cachedChildren
        }
        hasLocalCopy = true
        if let waiting = saveCoordinator.waitingClassicContent(documentID: documentID) {
            title = waiting.title
            savedTitle = waiting.title
        }
    }

    /// Updates `title` for a native-owned document and schedules a debounced native save
    /// without invoking the classic Markdown dirty/autosave funnel.
    func updateNativeTitle(_ text: String, scheduleSave: () -> Void) {
        guard !isDocumentDiscarded, !isDocumentPendingDelete else { return }
        guard title != text else { return }
        title = text
        hasPendingNativeTitleEdit = true
        scheduleSave()
    }

    /// Title and baseline handed to `DocumentSaveCoordinator.enqueueReplica` when the native
    /// debounce fires or flushes.
    func nativeEnqueueInputs(
        cached: CachedDocumentContent?, draft: PendingDraft?, fallbackTitle: String
    ) -> (title: String, baseline: DraftBaseline?) {
        let effectiveTitle =
            hasPendingNativeTitleEdit
            ? title
            : (draft?.title
                ?? saveCoordinator.knownServerTitle(documentID: documentID)
                ?? cached?.title
                ?? (title.isEmpty ? fallbackTitle : title))
        let baseline =
            draft?.baseline
            ?? nativeServerBaseline
            ?? cached.map {
                DraftBaseline(serverUpdatedAt: $0.serverUpdatedAt, markdown: $0.markdown, title: $0.title)
            }
        return (effectiveTitle, baseline)
    }

    /// Clears `hasPendingNativeTitleEdit` once `enqueuedTitle` has been persisted to the
    /// coordinator, unless a newer edit has already superseded it.
    func markNativeTitleEnqueued(title enqueuedTitle: String) {
        if title == enqueuedTitle {
            hasPendingNativeTitleEdit = false
        }
    }

    /// Clears a pending native title flag (for example when closing without flushing or
    /// adopting a server copy).
    func clearPendingNativeTitleEdit() {
        hasPendingNativeTitleEdit = false
    }

    /// Advances the in-memory native baseline timestamp after "Keep my version" resolves a
    /// recorded conflict, so subsequent edits do not re-detect the same conflict.
    func advanceNativeBaselineAfterConflict(serverUpdatedAt: Date) {
        let existing =
            nativeServerBaseline
            ?? contentCache.content(for: documentID).map {
                DraftBaseline(serverUpdatedAt: $0.serverUpdatedAt, markdown: $0.markdown, title: $0.title)
            }
        guard let existing else { return }
        nativeServerBaseline = DraftBaseline(
            serverUpdatedAt: serverUpdatedAt, markdown: existing.markdown, title: existing.title,
            markdownIsLocal: existing.markdownIsLocal, bodyIsUnknown: existing.bodyIsUnknown)
    }

    /// Seeds header and baseline metadata from the server responses already fetched
    /// during a first native open (`collaborationYDocState` and optional document detail),
    /// before the deferred classic offline-cache refresh completes.
    func applyNativeOpenMetadata(serverTitle: String?, serverUpdatedAt: Date?) {
        if let serverTitle {
            saveCoordinator.noteServerTitle(documentID: documentID, title: serverTitle)
        }
        guard !hasPendingNativeTitleEdit,
            saveCoordinator.pendingSave(documentID: documentID) == nil,
            saveCoordinator.storedDraft(documentID: documentID) == nil,
            syncConflict == nil
        else { return }
        lastSyncedAt = Date()
        if !isTitleFocused, let serverTitle, serverTitle != title {
            title = serverTitle
            savedTitle = serverTitle
        }
        if let serverUpdatedAt, nativeServerBaseline == nil {
            nativeServerBaseline = DraftBaseline(
                serverUpdatedAt: serverUpdatedAt, markdown: "", title: serverTitle, bodyIsUnknown: true)
        }
    }

    /// Updates coordinator title tracking, baseline, and clean on-screen title after a fresh
    /// native-reader fetch past `mayPredateSave`.
    func applyNativeServerContent(
        formatted: FormattedDocumentContent, leafNesting: LeafNestingOverlay, hasUnsavedNativeWork: Bool = false
    ) {
        if let serverTitle = formatted.title {
            saveCoordinator.noteServerTitle(documentID: documentID, title: serverTitle)
        }
        let serverCopy = serverCopyKeepingLeafNesting(
            fetched: formatted.content ?? "", overlay: leafNesting,
            known: contentCache.content(for: documentID)?.markdown)
        // If we only hold the first-open timestamp-only seed and the server has not moved past
        // it (`formatted.updatedAt == seededDate`), this fetch is provably the ancestor of any
        // edits made since open: fill in its body and title (clearing `bodyIsUnknown`) without
        // moving the timestamp, even while local native work is pending.
        if let existing = nativeServerBaseline,
            existing.bodyIsUnknown == true,
            let seededDate = existing.serverUpdatedAt,
            formatted.updatedAt == seededDate
        {
            nativeServerBaseline = DraftBaseline(
                serverUpdatedAt: seededDate, markdown: serverCopy, title: formatted.title ?? existing.title)
        }
        // Only advance the native baseline and clean title when no local work protects an
        // earlier ancestor.
        guard !hasPendingNativeTitleEdit,
            !hasUnsavedNativeWork,
            !saveCoordinator.hasSaveInFlight(documentID: documentID),
            saveCoordinator.pendingSave(documentID: documentID) == nil,
            saveCoordinator.storedDraft(documentID: documentID) == nil,
            syncConflict == nil
        else { return }
        let baselineRegresses =
            nativeServerBaseline?.serverUpdatedAt.map { formatted.updatedAt < $0 } ?? false
        guard !baselineRegresses else { return }
        nativeServerBaseline = DraftBaseline(
            serverUpdatedAt: formatted.updatedAt, markdown: serverCopy, title: formatted.title)
        lastSyncedAt = Date()
        if !isTitleFocused, let fetchedTitle = formatted.title, fetchedTitle != title {
            title = fetchedTitle
            savedTitle = fetchedTitle
        }
    }

    /// Resolves leaf nesting against the block tree for a native conflict-resolution fetch.
    func recoveringLeafNestingForNative(
        _ formatted: FormattedDocumentContent
    ) async -> (FormattedDocumentContent, LeafNestingOverlay) {
        await recoveringLeafNesting(formatted, availabilityToken: availability.token)
    }

    /// Installs fresh server metadata and cache after a native "Keep the server version"
    /// resolution has discarded local replica/draft work.
    func applyResolvedServerMetadataForNative(
        formatted: FormattedDocumentContent, leafNesting: LeafNestingOverlay, installClassicFallback: Bool
    ) {
        hasPendingNativeTitleEdit = false
        if installClassicFallback {
            installFetched(formatted, leafNesting: leafNesting)
            markAvailableAgain()
            return
        }
        let now = Date()
        let serverCopy = serverCopyKeepingLeafNesting(
            fetched: formatted.content ?? "", overlay: leafNesting,
            known: contentCache.content(for: documentID)?.markdown)
        if let serverTitle = formatted.title {
            title = serverTitle
            savedTitle = serverTitle
            saveCoordinator.noteServerTitle(documentID: documentID, title: serverTitle)
        }
        nativeServerBaseline = DraftBaseline(
            serverUpdatedAt: formatted.updatedAt, markdown: serverCopy, title: formatted.title)
        contentCache.save(
            CachedDocumentContent(
                documentID: documentID,
                title: formatted.title,
                markdown: serverCopy,
                syncedAt: now,
                serverUpdatedAt: formatted.updatedAt
            ), during: loadedSession)
        hasLocalCopy = true
        lastSyncedAt = now
        markAvailableAgain()
    }

    /// Whether the native route holds unsaved local work (for status captions and conflict
    /// indicators, where `hasLoadedContent` stays false).
    func isNativeLocalContentUnsaved(sessionHasPendingSave: Bool) -> Bool {
        guard isNativeStateOwnedByCurrentUser else { return false }
        if hasPendingNativeTitleEdit || sessionHasPendingSave
            || saveCoordinator.pendingSave(documentID: documentID) != nil
        {
            return true
        }
        return saveCoordinator.storedDraft(documentID: documentID) != nil
    }

    // MARK: - Saving

    /// Cancels the debounce and hands the current content to the save
    /// coordinator, which persists a draft immediately and saves in the
    /// background, outliving this screen.
    func flushPendingChanges() {
        liveWrite?.prepareForLocalEdit()
        // A composition that is no longer held still has characters nothing published.
        settleComposition()
        // Fire any pending live snapshot first. In live mode `isDirty` is false, so the classic
        // guard below early-returns; this line is what makes Done / background / onDisappear (all
        // funnel through here) persist the debounced live snapshot. A no-op when nothing is
        // pending or `liveWrite` is nil, so the classic flush is unchanged.
        liveWrite?.flushPendingLiveSnapshot()
        autosaveTask?.cancel()
        autosaveTask = nil
        dirtySince = nil
        // `hasLoadedContent` mirrors `startEditing`'s invariant at the exit: with
        // no content loaded, `currentMarkdown()` is the empty document, and a
        // full-overwrite save of that destroys the server copy. `isDocumentDiscarded`
        // (delete only — never the recoverable 404/403 state) keeps a deleted
        // document from acquiring a fresh draft and a doomed PATCH. This is the
        // funnel that must never be bypassed.
        guard !isDocumentDiscarded, hasLoadedContent, isDirty else { return }
        adoptQueuedTitleIfUnseen()
        isDirty = false
        let markdown = currentMarkdown()
        if markdown == savedMarkdown, title == savedTitle {
            return
        }
        savedMarkdown = markdown
        savedTitle = title
        displayedSourceMarkdown = markdown
        saveCoordinator.enqueue(
            documentID: documentID, title: title, markdown: markdown, baseline: serverBaseline,
            editedIn: loadedSession)
    }

    /// Manual save: flushes dirty edits, and retries the last content after a
    /// failure. The two are not exclusive — typing and undoing after a failed save
    /// leaves `isDirty` true with content that matches `savedMarkdown`, so the
    /// flush enqueues nothing. Returning there would swallow the retry and strand
    /// the document behind its failed save (`reconcileDraft` pins the screen while
    /// a failed save's draft survives).
    func saveNow() {
        guard !isDocumentDiscarded else { return }
        if isDirty {
            flushPendingChanges()
        }
        guard loadedSessionIsCurrent, saveCoordinator.pendingSave(documentID: documentID) == nil else { return }
        adoptQueuedTitleIfUnseen()
        // Retry a hard failure (`.failed`) or a queued transient one (`.pendingSync`).
        // The latter matters when the failure happened while online (a 5xx / rate
        // limit / HTTP-3 stall): the reconnect/foreground auto-sync triggers won't
        // fire, so this manual retry is the only resync without a background cycle.
        // The retry re-pushes the draft's content, so it descends from that draft's
        // own recorded baseline.
        // Exhaustive on purpose — see `hasUnsavedLocalContent`.
        switch saveCoordinator.state(for: documentID) {
        case .failed, .pendingSync:
            // A raw-owned draft refuses the classic writer, so it retries through the raw path.
            if saveCoordinator.storedDraft(documentID: documentID)?.replica != nil {
                saveCoordinator.retryReplicaDraft(documentID: documentID)
                return
            }
            saveCoordinator.enqueue(
                documentID: documentID, title: savedTitle, markdown: savedMarkdown,
                baseline: saveCoordinator.storedDraft(documentID: documentID)?.baseline, editedIn: loadedSession)
        case .idle, .saving, .saved:
            break
        }
    }

    /// Puts a title resolved by `draftSyncDecision` on screen, and on the stored draft so every
    /// replay funnel pushes the same one.
    ///
    /// Call sites pass the title of **any** `.push`; the guard below is what makes it an adopt.
    /// A push that keeps the draft's own title resolves to the title already on screen and no-ops
    /// — so the only thing that ever gets through is a title the decision took from the server,
    /// i.e. a co-author's rename the user's draft has no claim on (they never renamed it
    /// themselves; had they, the decision would say `.conflict` or keep theirs).
    ///
    /// `savedTitle` follows, so this can't read as an unsaved title edit and enqueue a spurious
    /// save: the adopted title is already in the draft (and in the push that carries it).
    private func adoptServerTitle(_ resolved: String) {
        guard resolved != title else { return }
        title = resolved
        savedTitle = resolved
        saveCoordinator.adoptServerTitle(documentID: documentID, title: resolved)
    }

    /// A background `syncPendingDrafts` replay can adopt a co-author's rename into this
    /// document's queued work while this screen is open — and the editor **never refetches on
    /// foreground** (it only flushes), which is exactly when that replay runs. Both save funnels
    /// PATCH a title, so pushing the on-screen one would revert the rename the replay just
    /// adopted.
    ///
    /// Unsaved local work outranks the server: a queued save (or the draft behind it) holds a
    /// title the server does not have yet, written either by this editor or by a replay that has
    /// just resolved it. Only when there is none does the newest **known server** title apply —
    /// which is how the rename still survives once the adopted save has landed and taken its
    /// draft with it. The one thing that outranks both is an **unflushed local rename** (`title
    /// != savedTitle`): the user's own edit, and what makes a reconcile call two titles a
    /// conflict rather than a merge.
    private func adoptQueuedTitleIfUnseen() {
        guard loadedSessionIsCurrent, title == savedTitle,
            let newestTitle = saveCoordinator.pendingSave(documentID: documentID)?.title
                ?? saveCoordinator.storedDraft(documentID: documentID)?.title
                ?? saveCoordinator.knownServerTitle(documentID: documentID),
            newestTitle != title
        else { return }
        title = newestTitle
        savedTitle = newestTitle
    }

    // MARK: - Conflict resolution

    /// "Keep my version": flush any in-progress edit first (so the held push captures
    /// the newest content), then release the coordinator's enqueue-hold and push —
    /// an unchecked, last-writer-wins overwrite the user chose (the overwritten
    /// server version is recoverable from the web's version history).
    func resolveConflictKeepingMine() {
        guard loadedSessionIsCurrent, let conflict = saveCoordinator.conflict(for: documentID) else { return }
        // The sheet promises "Overwrites the server copy", so it must never be a silent no-op.
        // By the lifecycle rule a conflict only stands while local work exists, so this is a
        // belt-and-braces check rather than an expected branch — but if there is genuinely
        // nothing to push, the record is moot and pushing the *on-screen* body would overwrite
        // the co-author with the server's own older copy. Release it instead.
        guard
            isDirty || saveCoordinator.pendingSave(documentID: documentID) != nil
                || saveCoordinator.storedDraft(documentID: documentID) != nil
        else {
            saveCoordinator.clearResolvedConflict(documentID: documentID)
            return
        }
        // Advance the **editor's** baseline too, not just the draft's. The coordinator's
        // `resolveConflictKeepingLocal` rewrites the stored draft so a failed push isn't
        // re-detected as the same conflict forever — but `enqueue` rebuilds the draft from
        // whatever baseline its *caller* passes, and `flushPendingChanges` passes this one.
        // So a stale `serverBaseline` here would clobber that advance on the very next
        // autosave (the likely sequence: the released push fails offline, the user keeps
        // typing) and the identical conflict would be re-detected and re-held — silently
        // undoing the answer they just gave. The user acknowledged the server's copy and
        // chose to overwrite it, so the on-screen content now descends from *that* server
        // state. Only the timestamp is knowable (`SyncConflict` carries no server markdown),
        // and only the timestamp is needed: rule 2's date check short-circuits first.
        // Mirror the coordinator's `?? draft.markdown` fallback exactly — do NOT fabricate `""`.
        // A legacy (baseline-less) draft leaves `serverBaseline == nil` here, and an empty
        // baseline body makes rule 2's content tiebreak match any **empty server document**.
        // (A `""` baseline body no longer implies fabrication: the create migration's diverged
        // path stamps one deliberately, with a nil clock. Carrying *that* forward inherits the
        // same tiebreak — but only after the user has answered "keep mine", so the push is what
        // they asked for. The warning below is about inventing one they did not.) Concretely:
        // a co-author who deliberately empties the doc would then be silently full-overwritten
        // instead of raising a new conflict. And this value *wins*: `flushPendingChanges()`
        // below re-enqueues with it, and `enqueue` persists the caller's baseline verbatim — so
        // the coordinator's protection is dead code on exactly the path (a dirty editor
        // resolving a conflict) it was written for. `currentMarkdown()` is precisely the body
        // the flush is about to push, so the tiebreak can only ever match our own writing.
        //
        // The **title** rides along unchanged, and the advanced timestamp is what makes the
        // answer stick for it too: `draftTitleOutcome` keeps the draft's title whenever the
        // server is no newer than the baseline, so the retry after a failed push pushes the title
        // the user chose rather than re-raising the title conflict they just answered.
        let baselineBeforeResolving = serverBaseline
        // With no baseline the body is the user's own (`markdownIsLocal`), which the Docs 6 save's
        // block preservation must never read as the server copy.
        serverBaseline = DraftBaseline(
            serverUpdatedAt: conflict.serverUpdatedAt, markdown: serverBaseline?.markdown ?? currentMarkdown(),
            title: serverBaseline?.title, markdownIsLocal: serverBaseline.map { $0.markdownIsLocal } ?? true,
            bodyIsUnknown: serverBaseline?.bodyIsUnknown)
        flushPendingChanges()
        // **Re-check after the flush.** `isDirty` is not proof there is anything to push:
        // `flushPendingChanges` enqueues nothing when the content serializes back to
        // `savedMarkdown` (the user edited and then undid it). The pre-flush guard passed, the
        // flush no-opped, `resolveConflictKeepingLocal` found no queued slot and no draft and
        // started nothing — yet the conflict was cleared, so the next clean revalidation
        // installed the co-author's body. The sheet promised "Overwrites the server copy" and
        // the user got precisely the outcome they declined. With nothing to push, the record is
        // simply moot: release it and leave the baseline alone.
        guard
            saveCoordinator.pendingSave(documentID: documentID) != nil
                || saveCoordinator.storedDraft(documentID: documentID) != nil
        else {
            // Nothing was pushed, so do not pretend we overwrote anything: put the baseline back.
            serverBaseline = baselineBeforeResolving
            saveCoordinator.clearResolvedConflict(documentID: documentID)
            return
        }
        saveCoordinator.resolveConflictKeepingLocal(documentID: documentID)
    }

    /// "Keep the server version": the one sanctioned discard. In order: **flush** any
    /// in-progress edit into the (held) draft, end the editing session, **fetch** the
    /// server body, re-check that nothing changed under the await, and only then discard
    /// the local work and install what was fetched. Nothing is destroyed until the body
    /// that replaces it is in hand, and no content is ever taken from the conflict record
    /// itself — it carries none by design.
    func resolveConflictKeepingServer() async {
        guard loadedSessionIsCurrent, saveCoordinator.conflict(for: documentID) != nil else { return }
        // **End the editing session properly, and do it before the fetch.** `finishEditing()`
        // is that teardown — flush, resync `rawMarkdown` to the edited blocks (only when they
        // diverged), reset mode/focus/selection, clear the error — and reusing it is what
        // keeps this in step with it. Hand-rolling the same steps had already drifted twice:
        //
        // 1. It cleared `isDirty` **without flushing**, so text typed after the pill appeared
        //    lived only in `blocks`. On every non-success exit below (the failed fetch — the
        //    *common* case here; `mayPredateSave`; a superseded generation) the screen went on
        //    rendering it while it existed in no draft, and with `isDirty` false
        //    `flushPendingChanges` early-returns forever, so navigating away lost it silently.
        // 2. It omitted the `rawMarkdown` resync, leaving the reading-mode source stale after
        //    a flushed edit.
        //
        // Flushing here costs nothing: the conflict is still recorded, so `enqueue` takes the
        // hold — nothing is pushed, the edit merely lands in the draft/queued slot, which the
        // snapshot below already treats as "part of what the user chose to discard". The
        // success path discards it as intended; every failure path leaves the screen exactly
        // backed by disk.
        finishEditing()

        // **Fetch before discarding.** Deleting the draft first and *then* refreshing
        // meant a failed fetch — the common case, since a conflict is usually reviewed
        // on the same flaky connection that caused it — left the discarded body still on
        // screen with nothing backing it on disk, the conflict record cleared, and the
        // stale baseline intact. The next keystroke would then full-overwrite the server
        // copy the user had explicitly chosen to keep. The draft may only be destroyed
        // once the body that replaces it is actually in hand.
        clearError()
        // Unreachable for a local document — no conflict can be recorded against an id the
        // server has never seen — but this is a *discarding* path, so it states the invariant
        // rather than relying on that. Returning keeps both the record and the draft.
        guard !isLocalDocument else { return }
        revalidationGeneration += 1
        let generation = revalidationGeneration
        let diagnosticsMarker = diagnostics?.marker()
        // The exact local work the user chose to discard. Only *this* may be destroyed —
        // note the held save is part of it (the enqueue-hold parks one whenever they kept
        // typing after the conflict landed), so this is a snapshot to compare against, not
        // an expectation of "nothing pending".
        let discardedDraft = saveCoordinator.storedDraft(documentID: documentID)
        let discardedSave = saveCoordinator.pendingSave(documentID: documentID)
        do {
            let saveMarker = saveCoordinator.saveMarker(documentID: documentID)
            let fetched = try await client.formattedContent(documentID: documentID)
            let (formatted, leafNesting) = await recoveringLeafNesting(
                fetched, availabilityToken: availability.token)
            guard generation == revalidationGeneration, !Task.isCancelled, loadedSessionIsCurrent else { return }
            // A body that may predate one of our own saves must never be installed (it
            // would resurrect what that save replaced, and the next full-overwrite save
            // would push it back). Keep the draft and the conflict so the user can retry.
            guard !saveCoordinator.mayPredateSave(saveMarker) else {
                showError(.editor_error_refresh)
                return
            }
            // The user can tap straight back into the document while this fetch is in
            // flight — ending the editing session above does not lock the screen. Work
            // made *after* they chose the server copy was never part of that choice, so
            // installing over it would destroy an edit they never agreed to discard (on
            // screen *and* on disk). Compare against the snapshot rather than demanding
            // "nothing pending": a save already held by the enqueue-hold *is* part of what
            // they chose to discard. Bail out and leave the conflict standing; the pill is
            // still there, so they can decide again with the new edit in hand.
            guard !isDirty,
                saveCoordinator.pendingSave(documentID: documentID) == discardedSave,
                saveCoordinator.storedDraft(documentID: documentID) == discardedDraft
            else { return }
            // The winning body is in hand: now it is safe to cost the user their draft.
            guard saveCoordinator.resolveConflictKeepingServer(documentID: documentID) else {
                showError(
                    .editor_error_refresh,
                    detail: saveCoordinator.failureReport(for: documentID))
                return
            }
            installFetched(formatted, leafNesting: leafNesting)
            markAvailableAgain()
            await loadChildren()
        } catch let error as DocsAPIError where error == .notFound || error == .forbidden {
            guard generation == revalidationGeneration else { return }
            becomeUnavailable()
            errorDetail = requestFailureDetail(after: diagnosticsMarker, in: diagnostics)
        } catch {
            guard generation == revalidationGeneration else { return }
            // The draft and the conflict record both survive, so the pill and sheet stay
            // available and everything on screen is still backed by disk.
            showError(
                .editor_error_refresh,
                detail: requestFailureDetail(after: diagnosticsMarker, in: diagnostics))
        }
    }

    /// The user is about to make local work that will full-overwrite a server body the app
    /// has **already fetched and shown them** (the "Updated" banner's stash). Dropping that
    /// stash silently is the same defect as skipping detection in `apply`'s dirty branch,
    /// just on the other side of the race: type one character *before* the fetch resolves and
    /// the push is held and the user is asked; type one character *after* it resolves and the
    /// identical push used to go through unchecked — no pill, no prompt, and the co-author's
    /// edit gone. Whether a destructive push is checked must not depend on when the finger
    /// lands, so record the conflict as the stash is abandoned.
    ///
    /// Guarded exactly like the other detection sites: no save may be in flight (the
    /// coordinator's invariant), and rule 1 is fed from `lastConfirmedPush(documentID:)` so a
    /// body that is *our own* confirmed write never conflicts against the user.
    private func abandonPendingFreshContent() {
        guard let pending = pendingFreshContent else {
            updateAvailable = false
            return
        }
        updateAvailable = false
        pendingFreshContent = nil
        guard !saveCoordinator.hasSaveInFlight(documentID: documentID) else {
            // Same rule as `apply`: a stash abandoned while a save is on the wire is still an
            // observed server body. Hand it over rather than dropping it — this was the one
            // detection site left that discarded an observation instead of deferring it.
            saveCoordinator.noteServerObservedDuringSave(
                documentID: documentID, serverUpdatedAt: pending.serverUpdatedAt, markdown: pending.markdown)
            return
        }
        // Optional baseline, and the draft's own clock for rule 3 — see `apply`'s dirty branch:
        // a legacy (baseline-less) draft must not be the one case that gets no detection.
        // The stash carries the title of the fetch that produced it, and `reconcileClean` already
        // applied that title on the spot (titles are never stashed, only bodies) — so an
        // untouched on-screen title still equals it and nothing here conflicts. If the user
        // renamed it since, the two disagree against a baseline older than both: the "renamed on
        // both sides" conflict, asked about rather than full-overwritten. Nothing is adopted
        // here: the title is already on screen.
        let draft = saveCoordinator.storedDraft(documentID: documentID)
        switch draftSyncDecision(
            baseline: serverBaseline,
            lastPushedMarkdown: saveCoordinator.lastConfirmedPush(documentID: documentID),
            localMarkdown: currentMarkdown(),
            draftTitle: title,
            draftUpdatedAt: draft?.updatedAt ?? dirtySince ?? Date(),
            serverTitle: pending.title,
            serverUpdatedAt: pending.serverUpdatedAt,
            serverMarkdown: pending.markdown)
        {
        case .conflict, .discardServerWins:
            saveCoordinator.recordConflict(documentID: documentID, serverUpdatedAt: pending.serverUpdatedAt)
        case .push:
            break  // nothing to ask about; the stash is simply abandoned
        }
    }

    /// `forcesClassicPath` skips the live-write forward for an edit whose result
    /// the live path provably cannot persist.
    ///
    /// `canEngageLiveWrite` inspects the projection *before* the edit, so an
    /// insert that introduces a node `YBlockProjection` does not model — today
    /// exactly `.attachment`, which encodes as a BlockNote `file` node — sails
    /// through it, integrates into the replica, broadcasts to peers, and then
    /// finds `fireSnapshot`'s re-check of `isFullyModeled` false and never
    /// PATCHes. Since the live branch also leaves `isDirty` false, the classic
    /// save never runs either, and the attachment reaches peers but is persisted
    /// by nothing this app controls. Taking the classic path instead makes the
    /// document downgrade out of live editing — which is where a document
    /// holding a `file` node belongs anyway, since the read side already refuses
    /// to engage on one.
    /// After an edit to the text or kind of `ids`: a nested link line the edit left unable to
    /// nest (prose now, or a heading) steps out past its nested siblings instead of being zeroed
    /// in place by `markDirty`'s normalization — which would end the list there and flatten
    /// every nested sibling after it (`detachingUnnestableBlocks`). An edit that keeps a link
    /// line a link line, or touches no nested block, changes nothing here. Written only when it
    /// moves something, so an ordinary keystroke doesn't rewrite the array.
    private func detachBlocksThatNoLongerNest(_ ids: [UUID]) {
        let detached = detachingUnnestableBlocks(Set(ids), in: blocks)
        if detached.map(\.id) != blocks.map(\.id) || detached.map(\.indent) != blocks.map(\.indent) {
            blocks = detached
        }
    }

    private func markDirty(forcesClassicPath: Bool = false) {
        // Live editing has no autosave timer to notice a composition whose block lost focus
        // without an unmark: the next edit anywhere publishes it first (`publishComposition`
        // clears the held text before it re-enters here, so this cannot recurse).
        settleComposition()
        // Every edit funnels here, so this is where a stranded indent (a parent
        // deleted, converted or moved away) is put right. Written only when it
        // changes anything, so an ordinary keystroke doesn't rewrite the array.
        let normalized = normalizedListIndents(blocks)
        if normalized.map(\.indent) != blocks.map(\.indent) {
            blocks = normalized
        }
        // Nested blocks — list items, and the media leaves nested under them —
        // have no live-write spelling: `BlockNoteWrite` diffs a flat block list,
        // and the projection reads a nested `blockGroup` as opaque. So a document
        // with any nesting takes the classic path and keeps this screen off the
        // live stream, exactly as an attachment does (`hasUnmodelableLocalEdit`).
        let nestsBlocks = blocks.contains { $0.indent > 0 }
        if nestsBlocks {
            hasUnmodelableLocalEdit = true
        }
        // Live-collaboration write path (C2c). When live-write mode is engaged the bridge
        // forwards this edit to the shared replica, broadcasts it to peers, and schedules the
        // debounced full-state snapshot — so the classic REST autosave must NOT also run (it
        // would double-save and fight the live stream). Returning here leaves `isDirty` false:
        // the replica + periodic snapshot own durability, and the classic dirty/draft
        // machinery stays out of it — and *staying* clean is what keeps `canEngageLiveEditing`
        // true so the document stays live. A `false` return (delegate absent, not engaged, or
        // a malformed replica fail-safed) is the downgrade: the classic path below runs exactly
        // as today and the edit is persisted, never lost. With `liveWrite == nil` this whole
        // block is a no-op (`nil?.x == true` is false), so the classic contract is unchanged.
        if !forcesClassicPath, !nestsBlocks, liveWrite?.forwardLocalEdit() == true {
            // A stash can exist here too: `canEngageLiveEditing` only guarantees no save/
            // draft/conflict was pending at *engage* time, and an A5 signal is suppressed
            // only while the bridge is actively applying live content — a pull-to-refresh
            // (or a signal that lands just as engagement drops and re-establishes) can still
            // set `pendingFreshContent` while a live session is running. That stash may carry
            // a co-author's REST-originated edit the live replica never saw (a classic client
            // saving without joining the collaboration room). Route it through the same
            // conflict-aware drop the classic path uses rather than discarding it silently —
            // `abandonPendingFreshContent` records a conflict only when the stash actually
            // diverges from `serverBaseline` (which the live path keeps current), so the
            // common case (no divergence) still drops the stash with no conflict. A recorded
            // conflict flips `canEngageLiveEditing` false, so the next `persistLiveSnapshot`
            // enqueue is held instead of full-overwriting the co-author's edit, and the
            // document downgrades to classic — never lost.
            abandonPendingFreshContent()
            return
        }

        // `dirtySince` FIRST: `abandonPendingFreshContent` feeds it to rule 3 as the local clock
        // for a baseline-less document, and a nil `dirtySince` there falls back to `Date()` —
        // which is always within tolerance of the server, so rule 3 would answer `.push`
        // unconditionally and drop the fetched server body with no conflict recorded.
        let now = Date()
        if dirtySince == nil {
            dirtySince = now
        }
        abandonPendingFreshContent()
        isDirty = true
        if let dirtySince, now.timeIntervalSince(dirtySince) >= Self.maxAutosaveDeferral,
            !holdsUnpublishedComposition
        {
            flushPendingChanges()
            return
        }
        let interval = autosaveInterval
        autosaveTask?.cancel()
        autosaveTask = Task { [weak self] in
            try? await Task.sleep(for: interval)
            guard !Task.isCancelled else { return }
            // A composition in progress is not saved by the timer; this attempt is dropped. The
            // commit reaches `markDirty` (or `settleComposition` does) and arms a fresh timer.
            guard let self, !self.holdsUnpublishedComposition else { return }
            self.flushPendingChanges()
        }
    }

    // MARK: - Live collaboration bridge

    /// The outbound live-write delegate, set by `EditorView` to the `LiveEditingBridge`
    /// once it is built (C2c). **Weak** — the bridge holds this view model strongly, so a
    /// strong reference here would be a retain cycle. `nil` (classic-only, and every unit
    /// test that doesn't set it) makes `markDirty`/`flushPendingChanges` behave exactly as
    /// before: `nil?.forwardLocalEdit() == true` is `false`, so the guard is a pure no-op.
    /// The manager is never referenced here — only this protocol.
    weak var liveWrite: EditorLiveWriteCoordinating?

    /// Latched once this screen has made an edit the shared replica cannot
    /// represent — an attachment insert, because `YBlockProjection` does not
    /// model the BlockNote `file` node, and any edit that leaves a block nested
    /// (a list item, or a photo/file/link under one), because the projection
    /// reads a nested `blockGroup` as opaque and `BlockNoteWrite` diffs a flat
    /// list.
    ///
    /// It is a **latch, not a momentary flag**, and that is the whole point.
    /// `markDirty(forcesClassicPath:)` keeps the insert off the live path so it
    /// is really persisted, which leaves the replica behind the document. That
    /// alone is not enough: `isDirty` clears when the save settles, so live
    /// editing would re-engage against the stale replica, and the very next peer
    /// update would diff the document against a projection missing the
    /// attachment and delete it — persisting the loss on the next snapshot. A
    /// document that has diverged this way stays classic for the life of the
    /// screen; reopening it is safe on its own, because a replica that then
    /// *does* carry the `file` node projects `.opaque` and never engages.
    ///
    /// Modelling `file` in the projection would remove the need for both this
    /// and `forcesClassicPath` — a named follow-up, deliberately not done here:
    /// `firstMismatch` re-parses without a server origin, so a modelled
    /// attachment would read back as a paragraph and every attachment would
    /// report a false fidelity mismatch until the origin is threaded into the
    /// projection too.
    private(set) var hasUnmodelableLocalEdit = false

    /// Whether a live-collaboration remote change may be applied to this screen
    /// right now (C2+; this is the gate the bridge consults before calling
    /// `applyLiveRemoteChange`). Every clause guards a fact the #76 offline-sync
    /// machinery already owns about local work — a live apply must never race or
    /// clobber it:
    ///  - `hasLoadedContent`: the funnel never creates content out of nothing —
    ///    same reason `startEditing`/`flushPendingChanges` guard on it.
    ///  - `!isDirty`: the user is mid-edit; their keystrokes, not a remote
    ///    change, own the screen until they flush.
    ///  - `!isDocumentDiscarded` / `!isUnavailable`: there is no live document to
    ///    apply onto (deleted, or a recoverable 404/403 has it torn down).
    ///  - no recorded conflict, stored draft, or pending save: any of these means
    ///    local work exists (queued, in flight, or awaiting the user's decision)
    ///    that a live apply could silently overwrite — it belongs to the
    ///    conflict-resolution/draft-replay machinery (`DraftSyncDecision`), not
    ///    to this funnel.
    ///  - `saveCoordinator.state(for:)` is `.idle` or `.saved` — not `.saving`
    ///    (a save is on the wire right now), `.pendingSync`, or `.failed`. This
    ///    restates the pending-save/stored-draft checks above from the
    ///    coordinator's own state machine, as belt-and-braces.
    var canEngageLiveEditing: Bool {
        guard hasLoadedContent, !isDirty, !isDocumentDiscarded, !isUnavailable else { return false }
        // Read-only for an account reason (unconfirmed, or another account's unsent edits here):
        // a live apply would write under an account that may not own this page.
        guard readOnlyNoteKey == nil else { return false }
        guard !saveCoordinator.isNativeOwned(documentID: documentID),
            !saveCoordinator.hasCheckpointedCreate(forServerID: documentID)
        else { return false }
        // The editor holds something the replica cannot represent. Re-engaging
        // would let the replica win: `liveChangeSet` compares the document
        // against the projection, sees a block the projection does not have, and
        // emits a `.remove` — converging the attachment back *out* of the
        // document and then snapshotting that over the server. See
        // `hasUnmodelableLocalEdit`.
        guard !hasUnmodelableLocalEdit else { return false }
        // A nested block — a list item, or a leaf nested under one — has no place
        // in the flat block list the live path diffs and applies (see
        // `markDirty`), whether it was typed here or loaded.
        guard !blocks.contains(where: { $0.indent > 0 }) else { return false }
        guard saveCoordinator.conflict(for: documentID) == nil else { return false }
        guard saveCoordinator.storedDraft(documentID: documentID) == nil else { return false }
        guard saveCoordinator.pendingSave(documentID: documentID) == nil else { return false }
        switch saveCoordinator.state(for: documentID) {
        case .idle, .saved:
            return true
        case .saving, .pendingSync, .failed:
            return false
        }
    }

    /// The one non-`install(...)` content-swap funnel: applies a live remote
    /// change set (already diffed by `liveChangeSet`, B5) to the on-screen
    /// blocks in place. Unlike `install`, it keeps the id of every block the
    /// change merely edits and preserves the caret — `install` keeps only the
    /// ids of blocks whose content is unchanged (`reusingBlockIDs`), gives an
    /// edited block a fresh one, and nulls the caret (see its body), which is
    /// exactly wrong for a peer's edit landing under the user's own cursor.
    ///
    /// Read-only from the save machinery's point of view: it advances the dirty
    /// baseline (`savedMarkdown`/`savedTitle`/`serverBaseline`) to the projected
    /// content so a later Done/tap-to-edit does not false-dirty against it, but
    /// it never sets `isDirty`, never calls `saveCoordinator.enqueue`, and never
    /// starts a `Task` — a live apply is a projection of state a peer already
    /// holds, not new local work for this device to push. `canEngageLiveEditing`
    /// is the caller's gate; this method re-checks only `hasLoadedContent`,
    /// because the funnel must never create content out of nothing. C2 adds the
    /// write path (local edits -> outgoing Yjs updates); this is the read side.
    func applyLiveRemoteChange(_ change: LiveChangeSet, projectedMarkdown: String, projectedTitle: String? = nil) {
        guard hasLoadedContent else { return }

        // Captured before any mutation: the pre-change order is what "the
        // neighbour that takes a removed block's position" is measured against,
        // and the focused block's own text is the "old" half of `transformedCaret`.
        let originalOrder = blocks.map(\.id)
        let focusedID = focusedBlockID
        let oldFocusedText = focusedID.flatMap { id in blocks.first { $0.id == id }?.text }

        for step in change.changes {
            switch step {
            case .update(let id, let kind, let text):
                guard let index = blockIndex(id) else { continue }
                // Not over uncommitted characters: UIKit owns them and the commit would overwrite
                // this anyway. The replica now holds the peer's text, so that becomes the baseline
                // the bridge diffs against, and the commit rebases the user's edit onto it
                // (`rebaseComposition`).
                if var held = compositionBaseText, held.id == id {
                    held.text = text
                    compositionBaseText = held
                    blocks[index].kind = kind
                    continue
                }
                blocks[index].kind = kind
                blocks[index].text = text
            case .insert(let id, let kind, let text, let afterID):
                let newBlock = EditorBlock(id: id, kind: kind, text: text)
                if let afterID, let afterIndex = blockIndex(afterID) {
                    blocks.insert(newBlock, at: afterIndex + 1)
                } else {
                    blocks.insert(newBlock, at: 0)
                }
            case .remove(let id):
                guard let index = blockIndex(id) else { continue }
                blocks.remove(at: index)
            case .move(let id, let afterID):
                guard let index = blockIndex(id) else { continue }
                let block = blocks.remove(at: index)
                if let afterID, let afterIndex = blockIndex(afterID) {
                    blocks.insert(block, at: afterIndex + 1)
                } else {
                    blocks.insert(block, at: 0)
                }
            }
        }
        // A settling tick a peer just removed or unticked has nothing left to settle.
        if !checklistSettling.isEmpty { checklistSettling.prune(keeping: blocks) }

        if let focusedID {
            if let index = blockIndex(focusedID) {
                // Still on screen. Only recompute the caret if its own text moved —
                // leaving it alone otherwise avoids churning a caret an unrelated
                // block's change had no business touching.
                let newText = blocks[index].text
                if let oldFocusedText, newText != oldFocusedText {
                    let currentCaret = selection?.location ?? cursorRequest?.offset ?? 0
                    let newCaret = transformedCaret(old: oldFocusedText, new: newText, caret: currentCaret)
                    cursorRequest = CursorRequest(blockID: focusedID, offset: newCaret)
                    selection = NSRange(location: newCaret, length: 0)
                }
            } else if let neighbourID = nearestSurvivingNeighbour(
                afterRemoving: focusedID, originalOrder: originalOrder)
            {
                // The focused block was removed remotely: follow the caret to
                // whatever now occupies (or last preceded) its position, rather
                // than stranding it on a block that no longer exists.
                focusBlock(neighbourID, cursorAt: 0)
            } else {
                focusedBlockID = nil
                cursorRequest = nil
                selection = nil
            }
        }

        rawMarkdown = projectedMarkdown
        displayedSourceMarkdown = projectedMarkdown
        // Trusted to already be the canonical serialization of the blocks just
        // applied (the bridge's projection is produced through the same
        // markdown path `serializeMarkdown` is) — using it directly here, rather
        // than re-serializing `blocks`, is what keeps this baseline meaning the
        // same thing `install`'s `savedMarkdown = serializeMarkdown(blocks)`
        // does: an unchanged document never trips a later autosave.
        savedMarkdown = projectedMarkdown
        if let projectedTitle {
            title = projectedTitle
            savedTitle = projectedTitle
        }
        serverBaseline = DraftBaseline(
            serverUpdatedAt: nil, markdown: projectedMarkdown, title: projectedTitle ?? title)
    }

    /// Persist a live-collaboration full-state snapshot (C2c). Called by the bridge when the
    /// ~60 s debounce fires (or is flushed via `flushPendingLiveSnapshot`). `projectedMarkdown`
    /// is our replica's render of `snapshot`, so it is the body every reconcile/baseline/
    /// cache rule keys off — exactly as a classic save's markdown. Advancing the dirty baseline
    /// to it keeps the classic machinery coherent for a later **downgrade**: a subsequent classic
    /// save sees `draftSyncDecision` rule 1 (`lastConfirmedPush` == the server body this snapshot
    /// wrote) and resolves `.push`, never a false conflict.
    ///
    /// Guarded like every save funnel: no content loaded, or a deleted document, would let a
    /// snapshot write-ahead a draft (and PATCH) for something that must not be saved.
    func persistLiveSnapshot(_ snapshot: Data, projectedMarkdown: String) {
        guard hasLoadedContent, !isDocumentDiscarded else { return }
        // A snapshot scheduled before this screen made an edit the replica can't
        // hold (a nested list item, an attachment) encodes the replica without it.
        // The classic save owns the document from that edit on; enqueueing this
        // would overwrite it latest-wins and reset the dirty baseline to match.
        guard !hasUnmodelableLocalEdit else { return }
        saveCoordinator.enqueueLiveSnapshot(
            documentID: documentID, snapshot: snapshot, projectedMarkdown: projectedMarkdown,
            title: title, baseline: serverBaseline, editedIn: loadedSession)
        savedMarkdown = projectedMarkdown
        displayedSourceMarkdown = projectedMarkdown
        lastSyncedAt = Date()
        // Our own push; rule 1 recognises it, so `serverUpdatedAt` may stay nil (mirrors
        // `applyLiveRemoteChange`). Carry the prior server timestamp when we had one: if this
        // snapshot never reaches the server (transient failure) the server is still at that
        // timestamp, so rule 2 replays by timestamp rather than raising a spurious conflict.
        serverBaseline = DraftBaseline(
            serverUpdatedAt: serverBaseline?.serverUpdatedAt, markdown: projectedMarkdown, title: title)
    }

    /// The surviving block that should take focus when the block the caret was
    /// in is removed by a live change: the next block in the pre-change order
    /// that still exists (the one that visually "takes its position"), else the
    /// nearest surviving block before it, else nil when nothing survived.
    private func nearestSurvivingNeighbour(afterRemoving removedID: UUID, originalOrder: [UUID]) -> UUID? {
        guard let removedIndex = originalOrder.firstIndex(of: removedID) else { return nil }
        let survivors = Set(blocks.map(\.id))
        for id in originalOrder[(removedIndex + 1)...] where survivors.contains(id) {
            return id
        }
        for id in originalOrder[..<removedIndex].reversed() where survivors.contains(id) {
            return id
        }
        return nil
    }

    // MARK: - Helpers

    private func blockIndex(_ blockID: UUID) -> Int? {
        blocks.firstIndex { $0.id == blockID }
    }

    private func focusBlock(_ blockID: UUID, cursorAt offset: Int) {
        focusedBlockID = blockID
        cursorRequest = CursorRequest(blockID: blockID, offset: offset)
        // Programmatic caret moves don't echo back through the text view's
        // delegate, so keep the tracked selection in sync here.
        selection = NSRange(location: offset, length: 0)
    }

    private func isListKind(_ kind: BlockKind) -> Bool {
        blockIsListItem(kind)
    }

    private func continuationKind(after kind: BlockKind) -> BlockKind {
        switch kind {
        case .bulletItem:
            return .bulletItem
        case .numberedItem:
            return .numberedItem
        case .checklistItem:
            return .checklistItem(checked: false)
        default:
            return .paragraph
        }
    }
}

/// Releases a `DocumentSaveCoordinator` open-editor hold when it is deallocated.
///
/// The hold must last as long as the *screen*, not as long as the screen is visible — see
/// `EditorViewModel.noteEditorAppeared` for what goes wrong otherwise. Tying it to an object
/// owned by the view model turns "the view left the hierarchy" into the release, which is the
/// event actually wanted and the one SwiftUI gives no direct hook for.
private final class OpenEditorRegistration: Sendable {
    private let onRelease: OSAllocatedUnfairLock<(@Sendable () -> Void)?>

    init(onRelease: @escaping @Sendable () -> Void) {
        self.onRelease = OSAllocatedUnfairLock(initialState: onRelease)
    }

    /// Suppresses the `deinit` callback when the caller has already released synchronously.
    func cancel() {
        onRelease.withLock { $0 = nil }
    }

    deinit {
        let release = onRelease.withLock { callback -> (@Sendable () -> Void)? in
            let current = callback
            callback = nil
            return current
        }
        release?()
    }
}
