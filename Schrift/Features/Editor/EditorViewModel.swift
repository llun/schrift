import Foundation
import os

@MainActor
@Observable
final class EditorViewModel {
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
    /// nil = no fetched *or cached* knowledge (the view must not claim "no
    /// subpages"); [] = a real result — fetched this session or restored from
    /// the children cache — with none existing.
    var subpages: [Document]? = nil
    var isLoading = false
    let availability: OnlineAvailability
    var errorKey: L10nKey?
    /// The server's own words about the failure behind `errorKey`, when it had any.
    /// Every 404 maps to `.notFound` and reads as "deleted", so a missing route or a proxy
    /// hiccup is indistinguishable from a deletion without this.
    var errorDetail: String?
    /// True while the editable header title field currently holds focus.
    var isTitleFocused = false

    var lastSyncedAt: Date? = nil
    var hasLocalCopy = false
    /// Native title edits made on-device that the debounced save scheduler has not yet handed
    /// over to `DocumentSaveCoordinator.enqueueReplica`.
    private(set) var hasPendingNativeTitleEdit = false
    /// Server baseline recorded for native saves before any stored draft exists.
    @ObservationIgnored private var nativeServerBaseline: DraftBaseline?
    /// The title on screen when the pending rename began: what the rename started from.
    @ObservationIgnored private var titleBeforeNativeEdit: String?
    /// Titles primed by native page-link picks, keyed by signed-in owner so one
    /// account's primed titles are never visible after switching accounts.
    @ObservationIgnored private var recordedNativeDocumentTitles: [UUID: [UUID: String]] = [:]
    /// Bumped when `recordedNativeDocumentTitles` changes so open native editors refresh link chips.
    private(set) var recordedNativeDocumentTitlesRevision = 0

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

    /// This screen is being replaced by one for the document's server id after a local create
    /// migrated: drop the open-editor holds now rather than at `deinit`, so the replacement
    /// registers under the server id and nothing keeps deferring work under the dead local id.
    func endForDocumentMigration() {
        // The registration's own release is deferred to a `deinit` hop, so release its holds
        // here, synchronously, exactly as `setOpenEditorWritable` does.
        if let registration = openEditorRegistration {
            registration.cancel()
            openEditorRegistration = nil
            saveCoordinator.releaseOpenEditor(documentID: documentID, wasWritable: false)
        }
        if let registration = writableEditorRegistration {
            registration.cancel()
            writableEditorRegistration = nil
            saveCoordinator.releaseWritableOpenEditor(documentID: documentID)
        }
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
    /// The same log the shared client records into — the screen that pushed this one hands
    /// it over. nil in previews and tests, which simply means no detail is offered.
    let diagnostics: APIDiagnosticsLog?

    /// Set once the document is deleted locally, so nothing can file new work under it.
    private(set) var isDocumentDiscarded = false
    /// A 404/403 declared the document gone. Unlike a delete this is **recoverable**
    /// — the screen stays mounted with its pull-to-refresh, and a 404 can still be a proxy
    /// hiccup (only an *HTML* 404 is separated out, as `.routeNotFound`, and never lands
    /// here). It is discharged by a fetch that puts content back on screen, or — for the
    /// native open's own refusal banner — by a later open landing anywhere else
    /// (`markAvailableAgain`).
    private(set) var isUnavailable = false
    private let entryIntent: NewDocumentEntryIntent?
    private var initialTitleFocusPending = false
    /// Latest-wins guard for the children list: bumped by every loadChildren(),
    /// a successful addSubpage(), and the purge paths, so a stale in-flight
    /// listChildren snapshot can never overwrite (and durably cache) a newer
    /// mutation. Read-only outside the type so tests can pin the bumps whose
    /// interleaving can't be simulated (MockURLProtocol serializes requests).
    private(set) var childrenGeneration = 0

    init(
        client: DocsAPIClient,
        documentID: UUID,
        title: String,
        saveCoordinator: DocumentSaveCoordinator,
        entryIntent: NewDocumentEntryIntent? = nil,
        serverOrigin: String = "",
        signedInUser: SignedInUserStore = SignedInUserStore(),
        contentCache: DocumentContentCacheStore? = nil,
        childrenCache: DocumentChildrenCacheStore? = nil,
        listCache: DocumentCacheStore? = nil,
        autosaveInterval: Duration = .seconds(10),
        diagnostics: APIDiagnosticsLog? = nil,
        availability: OnlineAvailability = OnlineAvailability()
    ) {
        self.client = client
        self.availability = availability
        self.documentID = documentID
        self.title = title
        self.saveCoordinator = saveCoordinator
        self.loadedSession = saveCoordinator.signedInSession
        self.entryIntent = entryIntent
        self.serverOrigin = serverOrigin
        self.signedInUser = signedInUser
        self.contentCache = contentCache ?? DocumentContentCacheStore(serverOrigin: client.serverOrigin)
        self.childrenCache = childrenCache ?? DocumentChildrenCacheStore(serverOrigin: client.serverOrigin)
        self.listCache = listCache ?? DocumentCacheStore(serverOrigin: client.serverOrigin)
        self.autosaveInterval = autosaveInterval
        self.diagnostics = diagnostics
        // A sub-page whose deletion has landed leaves the Subpages list. The children cache is
        // purged by the coordinator, but `subpages` is this view model's own array — and
        // leaving the row does worse than linger, since the tombstone is gone and it would
        // **un-strike** back into looking like a live document that opens a 404.
        // The shared delete ladder, for the Subpages list's swipe action. Assigned before the
        // observer below, which captures `self`.
        self.actions = DocumentActions(
            client: client, saveCoordinator: saveCoordinator, signedInUser: signedInUser)
        saveCoordinator.observeDocumentDeleted(
            self,
            // Restored from the trash while this page stayed open beside it: its row is back too.
            restored: { [weak self] _ in Task { await self?.loadChildren() } }
        ) { [weak self] documentID in
            self?.noteDocumentDeleted(documentID)
        }
        saveCoordinator.observeDocumentMoved(self) { [weak self] event in
            self?.noteDocumentMoved(event)
        }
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

    /// Marks the document unavailable (404/403) — a native conflict resolution fetch, or a refused
    /// open — with the server's words beneath. Any durable replica or draft is the caller's to keep.
    func recordNativeUnavailableError(after marker: Int?) {
        becomeUnavailable()
        errorDetail = requestFailureDetail(after: marker, in: diagnostics)
    }

    var saveState: SaveState {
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
    /// `becomeUnavailable` and leave a document the user is actively writing in reading
    /// "no longer available".
    ///
    /// Nothing is lost when that happens — the teardown flushes first, the draft survives, and
    /// `releaseHeldSave` refuses for a pending-create id — but the screen is unusable, which is
    /// the whole feature. The save path needs no gate here: the coordinator's four holds
    /// already park every save that would name such an id.
    var isLocalDocument: Bool {
        saveCoordinator.isPendingCreate(documentID: documentID)
    }

    /// Whether a **listed row** is a document created on this device. The Subpages section
    /// needs it per row: a sub-page minted here carries a record whose `destroy` is false
    /// (what the server would allow for an id it has never seen), yet dropping the record is
    /// exactly what its Delete does.
    func isLocalDocument(_ document: Document) -> Bool {
        saveCoordinator.isPendingCreate(documentID: document.id)
    }

    /// The user has asked for this document to be deleted and the server has not been told
    /// yet. Reachable even though every list strikes such a row through and offers an undo
    /// instead of opening it: an in-document link names an id directly, a pushed
    /// `NavigationPath` value outlives the deletion, and on iPad the detail column can still
    /// be holding it.
    ///
    /// The editor's gate (`isPendingDelete`: this server, failing closed while identity is
    /// unknown or the tombstone's owner is), so no write reaches a document the coordinator
    /// holds every save for. The banner shows whenever it holds; its Undo only where
    /// `canUndoPendingDeleteForThisDocument` says Undo can act. Device-wide refusal cache
    /// protection asks `hasPendingDeleteOnAnyServer(documentID:)` instead.
    var isDocumentPendingDelete: Bool {
        saveCoordinator.isPendingDelete(documentID: documentID)
    }

    /// Whether the banner's Undo can clear the tombstone: the signed-in account's own, on this
    /// server — the predicate `cancelPendingDelete` acts on.
    var canUndoPendingDeleteForThisDocument: Bool {
        saveCoordinator.isListablePendingDelete(
            documentID: documentID, currentUserID: signedInUser.userID)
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
        let coordinator = saveCoordinator
        let id = documentID
        openEditorRegistration = OpenEditorRegistration {
            // `deinit` is nonisolated, so hop rather than call directly. A turn's delay is
            // harmless: the only consumer is the replay, which is itself trigger-driven.
            Task { @MainActor in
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

    /// The terminal 404/403 message is discharged: by a 200 whose body put content back on
    /// screen, or by a later native open landing elsewhere after its own refusal banner.
    func markAvailableAgain() {
        guard isUnavailable else { return }
        isUnavailable = false
        clearError()
    }

    /// The fetched body with the leaf nesting the server's markdown export flattened put back
    /// from the document's BlockNote tree (`markdownRecoveringLeafNesting`) — or `formatted`
    /// unchanged, which is exactly today's flat rendering.
    ///
    /// Every content read that installs or compares a server body goes through this, *before*
    /// the cache write-through and the native baseline see it, so everything downstream works
    /// on one body. (They would agree anyway: `canonicalMarkdown` is leaf-nesting insensitive,
    /// so the overlay can never make a body read as changed or diverged.)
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
    /// see `cacheServerCopy`). Every early return here is `.unknown`.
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
        // An in-flight save can still land after this purge and write the full body
        // back into the cache — on a 403, revoked content reappearing on disk.
        saveCoordinator.suppressLocalWriteThrough(documentID: documentID)
        isUnavailable = true
        purgeCachedCopies()
        subpages = nil
        hasLocalCopy = false
        lastSyncedAt = nil
        // A title-focus request the header never claimed must not outlive the session it
        // belonged to, or a later manual Edit would select the title as if just created.
        initialTitleFocusPending = false
        errorKey = unavailableMessageKey
        errorDetail = nil
    }

    /// The page's cached body, its cached subpage list and its row in every cached parent list.
    private func purgeCachedCopies() {
        contentCache.remove(documentID: documentID)
        childrenCache.remove(parentID: documentID)
        childrenCache.removeDocument(documentID)
        // Discard any in-flight children snapshot — landing after the purge,
        // it would re-cache the list for a deleted or revoked document.
        childrenGeneration += 1
        saveCoordinator.noteContentCached()
    }

    /// Opening this page got a confirmed 404 or 403 about the page itself: may its cached copies
    /// go, as a definitive 404/403's always have? The caller then closes the page and shows the
    /// terminal state, which purges them (`NativeEditorOpen.closeRefusedPage`, `becomeUnavailable`).
    ///
    /// Never while unsent work names the page — any account's draft on this server or waiting for
    /// one, a queued or in-flight save, a pending create or deletion, a queued photo, or unsent
    /// native work (`hasUnsentNativeWork`): the headless native save takes its title and baseline
    /// from the cached body, and a revived deletion its markdown, so the cache stays for as long
    /// as that work can still be sent. Nor while a store of unsent work cannot be read.
    func mayForgetPageAfterRefusal(hasUnsentNativeWork: Bool = false) -> Bool {
        loadedSessionIsCurrent && !hasUnsentNativeWork && !isLocalDocument
            && saveCoordinator.hasNoUnsentWork(documentID: documentID)
    }

    /// Refreshes the offline cache for a native reader without touching the on-screen
    /// replica: a closed open, a sign-out or a deletion never re-caches the body.
    /// A 404/403 that is still current, under the sign-in the read was sent with, is handed to
    /// `onRefused` with the diagnostics marker taken before the read and that sign-in (the caller
    /// confirms it with Django before forgetting anything), then thrown. A non-JSON 404/403 is no answer.
    func refreshOfflineCacheForNativeReader(
        isCurrent: () -> Bool, hasUnsavedNativeWork: () -> Bool = { false },
        onRefused: (_ diagnosticsMarker: Int?, _ signIn: (@Sendable () -> Bool)?) async -> Void = { _, _ in }
    ) async throws -> Bool {
        guard !Task.isCancelled, !availability.isOffline, !isLocalDocument, !isDocumentPendingDelete,
            !isDocumentDiscarded
        else { return false }
        let token = availability.token
        let marker = saveCoordinator.saveMarker(documentID: documentID)
        let diagnosticsMarker = diagnostics?.marker()
        // A cookie handover moves the sign-in before the cookies: a refusal sent with another
        // login's cookies says nothing about this account's page.
        let signIn = saveCoordinator.signInIsCurrent?()
        let fetched: FormattedDocumentContent
        do {
            fetched = try await DocsAPIClient.refusalRead(signIn: signIn) {
                try await client.formattedContent(documentID: documentID)
            }
        } catch let error as DocsAPIError where error == .notFound || error == .forbidden {
            if !Task.isCancelled, availability.permitsResponse(for: token), isCurrent(), signIn?() != false {
                await onRefused(diagnosticsMarker, signIn)
            }
            throw error
        }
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
        // later open can build a baseline from it. The native baseline is deliberately
        // *not* advanced here: the on-screen edits do not descend from this
        // just-observed server body, and moving the baseline forward would let a
        // queued push sail past the conflict check over a web edit we just saw.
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
        saveCoordinator.noteContentCached()
    }

    /// The server confirmed this document is gone: purge every local copy so a retained
    /// Search/Shared result cannot render its full cached content indefinitely.
    func handleDidDelete() {
        purgeCachedCopies()
        saveCoordinator.discardPendingWork(documentID: documentID)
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
        isDocumentDiscarded = true
    }

    /// The sub-pages the screen renders: the fetched list with this device's unsynced
    /// children merged in at read time. A local child whose replay is parked (`.failed`, or
    /// blocked for this build) is otherwise unreachable from every list in the app while its
    /// body sits on disk.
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

    /// This screen's own document is gone from the server, and this screen was not the one
    /// that deleted it — so nothing pops it, and it has to make itself terminal.
    ///
    /// The purge runs *and* the screen goes terminal, exactly as a 404/403 revalidation
    /// leaves it: content cleared and the "no longer available" message on screen.
    /// Pull-to-refresh is then the honest recovery — it re-fetches, 404s, and says the same
    /// thing.
    private func handleDeletionLanded() {
        handleDidDelete()
        subpages = nil
        hasLocalCopy = false
        lastSyncedAt = nil
        isUnavailable = true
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

    /// Cancel the signed-in account's queued deletion of **this** document on this server —
    /// offered only where `canUndoPendingDeleteForThisDocument` holds.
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
        let session = signedInUser.session
        guard let fetched = try? await client.listChildren(documentID: documentID) else { return }
        // Superseded by a newer fetch or a createChild while in flight: a
        // pre-create snapshot must not overwrite (and durably cache) a list
        // missing the just-added child. Nor may a list fetched for the previous account land.
        guard generation == childrenGeneration, availability.permitsResponse(for: availabilityToken),
            session.ownsList(now: signedInUser.session), !Task.isCancelled
        else { return }
        subpages = fetched
        saveCoordinator.pins.didReadFlags(fetched, ownerUserID: pinOwner, fetchedAt: pinRevision)
        childrenCache.save(fetched, for: documentID)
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
    /// sign-out, and the native open seeds `subpages` from it synchronously. `mergedSubpages` supplies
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
            // survives into the *next* user's session: the native open seeds `subpages` from it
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
        // **A page the server says is gone has no parent to file a child under.** The screen
        // still renders the Subpages section under the refusal banner, so the affordance is
        // hidden there too; this is the guard behind it. It runs before `clearError()` so a
        // stray call cannot take the banner down and, offline, mint a local child naming a
        // parent the server no longer serves.
        guard !isUnavailable else { return nil }
        clearError()
        // **Nothing may be filed inside a document that has just been deleted.** The screen
        // stays interactive for the moment between the Options sheet dismissing and
        // the pop, and anything reachable there needs its own gate. Pre-existing rather than new
        // — the delete clears the create record, so `isLocalDocument` is already false by the time
        // this could be tapped, and the pre-2026-08-06 gate let the button through for exactly the
        // same window — but it is reachable and it is destructive in one shape: offline, the POST
        // below fails `.network`, the fallback mints a sub-page naming a parent record the delete
        // has removed, and with nothing left to gate it the replay POSTs it, the probe 404s, and
        // it is re-rooted. A document the user threw away comes back as a stray root.
        guard !isDocumentDiscarded else { return nil }
        // Nor inside one whose deletion is queued. The screen that deleted it popped and every
        // fresh editor is gated at the native open, but this one may have been reached by a link or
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
            // A new subpage has no title, as Home's new document has none: the lists and the
            // editor's header show the localized "Untitled" for a blank one.
            return saveCoordinator.createLocalDocument(
                title: "", parentID: documentID, ownerUserID: ownerUserID)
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
                title: "", parentID: documentID, ownerUserID: ownerUserID)
        }
        let child: Document
        do {
            child = try await client.createChild(documentID: documentID, title: "")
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
                // (the children read fails, or is cancelled with the body read). The same reasoning
                // the local-parent branch above and `appendChild`'s cache filter already
                // give: the merge layer is the single source of local rows.
                return saveCoordinator.createLocalDocument(
                    title: "", parentID: documentID, ownerUserID: ownerUserID)
            }
            // Deliberately not `becomeUnavailable()`, unlike the load/refresh paths: a 403
            // here means "you may not add children to this document", not "this document
            // was taken away from you". Tearing the editor down would discard the user's
            // open document over a failed sub-page.
            showError(.editor_error_add_subpage)
            return nil
        }
        saveCoordinator.noteReceivedSubpage(of: documentID)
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
        // A downloaded page opens without a connection too.
        if availability.showsOfflineStatus, let downloaded = downloadedPage(linkedID) { return downloaded }
        do {
            return try await client.document(documentID: linkedID)
        } catch DocsAPIError.sessionExpired {
            // The shared client's `onSessionExpired` hook already raised the re-login
            // sheet. A second banner telling the user to "try again" would compete with it.
            return nil
        } catch {
            // The first request to find out that the connection is gone.
            if case DocsAPIError.network = error, let downloaded = downloadedPage(linkedID) { return downloaded }
            // Deliberately not `becomeUnavailable()`, unlike the load/refresh paths: a
            // 404/403 here is about the *linked* document and says nothing about the one on
            // screen. Tearing that down would discard it — and any unsaved edit — over a
            // dead link.
            showError(.editor_error_open_link)
            return nil
        }
    }

    private func downloadedPage(_ documentID: UUID) -> Document? {
        contentCache.offlineLibrary?.pages.first { $0.id == documentID }
    }

    // MARK: - Editing session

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

    /// Account-scoped page candidates (`subpages`, signed-in Home lists, their
    /// cached children, and the signed-in account's downloaded offline library)
    /// for the native `[[` and slash `"Link a page"` pickers, excluding this
    /// document and pending creates/deletes, without duplicates.
    func nativePageLinkCandidates() -> [Document] {
        filterAvailablePageLinkCandidates(cached: accountScopedCachedDocuments()).filter { $0.id != documentID }
    }

    private func accountScopedCachedDocuments() -> [Document] {
        let homeLists = signedInUser.userID.map { listCache.documents(fetchedFor: $0) } ?? []
        let parents = Set([documentID] + (subpages ?? []).map(\.id) + homeLists.map(\.id))
        return homeLists + childrenCache.children(ofParents: parents) + downloadedPages
    }

    /// The signed-in account's downloaded pages. Kept in memory: the pickers ask on every
    /// keystroke, and each read of the library fetches its whole file.
    private var downloadedPages: [Document] {
        guard let owner = signedInUser.userID else { return [] }
        let revision = DocumentContentCacheStore.offlineLibraryRevision
        if let memo = downloadedPagesMemo, memo.owner == owner, memo.revision == revision { return memo.pages }
        let pages = contentCache.offlineLibrary?.pages ?? []
        downloadedPagesMemo = (owner, revision, pages)
        return pages
    }
    @ObservationIgnored private var downloadedPagesMemo: (owner: UUID, revision: UInt64, pages: [Document])?

    private func filterAvailablePageLinkCandidates(cached: [Document]) -> [Document] {
        // `subpages` is live state, so it is merged on every read rather than memoized, and
        // first: it is the freshest copy of the documents it holds. First copy wins per id,
        // so fresher list rows beat the offline library snapshot without duplicates.
        var seen = Set<UUID>()
        return ((subpages ?? []) + cached).filter {
            !saveCoordinator.isPendingCreate(documentID: $0.id)
                && !saveCoordinator.isPendingDelete(documentID: $0.id)
                && seen.insert($0.id).inserted
        }
    }

    /// Snapshot of every source `cachedDocumentTitle(for:)` reads, so the native
    /// editor refreshes page-link chip titles only when one of them changes.
    struct DocumentTitleVersion: Equatable {
        struct SubpageTitle: Equatable {
            let id: UUID
            let title: String?
        }

        let documentTitle: String
        let subpages: [SubpageTitle]?
        let signedInUserID: UUID?
        let recordedTitlesRevision: Int
        let listCacheRevision: UInt64
        let childrenCacheRevision: UInt64
        let offlineLibraryRevision: UInt64
    }

    var documentTitleVersion: DocumentTitleVersion {
        // Observed only, so a finished download reaches this view: the revisions below are not.
        _ = saveCoordinator.contentCacheWrites
        _ = DocumentListCacheObserver.shared.revision
        return DocumentTitleVersion(
            documentTitle: title,
            subpages: subpages?.map { DocumentTitleVersion.SubpageTitle(id: $0.id, title: $0.title) },
            signedInUserID: signedInUserID,
            recordedTitlesRevision: recordedNativeDocumentTitlesRevision,
            listCacheRevision: DocumentCacheStore.changeRevision,
            childrenCacheRevision: DocumentChildrenCacheStore.changeRevision,
            offlineLibraryRevision: DocumentContentCacheStore.offlineLibraryRevision)
    }

    /// Primes an in-memory title for a page picked in the native `[[` or slash
    /// picker under the signed-in owner so its chip renders immediately without
    /// leaking across accounts.
    func recordNativeDocumentTitle(_ title: String, for targetID: UUID) {
        guard let ownerUserID = signedInUser.userID,
            let safeTitle = NativeInlineObject.clippedNonEmptyDisplayText(title)
        else { return }
        if recordedNativeDocumentTitles[ownerUserID]?[targetID] != safeTitle {
            recordedNativeDocumentTitles[ownerUserID, default: [:]][targetID] = safeTitle
            recordedNativeDocumentTitlesRevision &+= 1
        }
    }

    /// Cached title for a linked document within this account's known scope
    /// (current document, subpages, signed-in Home lists, their cached children,
    /// and the signed-in account's downloaded offline library).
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
        if let title = downloadedPages.first(where: { $0.id == targetID })?.title, !title.isEmpty {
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

    // MARK: - Native title & shell metadata

    /// The subpages this device knows: the last fetched list, else the offline download's.
    private var cachedSubpages: [Document]? {
        childrenCache.children(for: documentID) ?? contentCache.offlineLibrary?.children(of: documentID)
    }

    /// Authoritative title for native replica saves.
    ///
    /// Precedence for the authoritative title:
    /// an unconfirmed rename (pending save, then stored draft) -> coordinator's known server title
    /// -> cached content -> any other pending save or draft title -> row title.
    func seedNativeMetadataIfNeeded(includeLocalDrafts: Bool = true) {
        if subpages == nil, let cachedChildren = cachedSubpages {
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
        let pendingRenameTitle: String? =
            if let pendingSave, pendingSave.sendsTitle { pendingSave.title } else { storedDraft?.pendingTitle }
        if !hasPendingNativeTitleEdit,
            let seededTitle = pendingRenameTitle
                ?? saveCoordinator.knownServerTitle(documentID: documentID)
                ?? cached?.title
                ?? unlessEmpty(pendingSave?.title)
                ?? unlessEmpty(storedDraft?.title)
        {
            title = seededTitle
        }
    }

    /// Seeds metadata (`title`, cached `subpages`, `hasLocalCopy`) for the read-only
    /// waiting-classic route from the waiting classic draft / queued save / checkpointed create
    /// without invoking classic content loading or weakening `seedNativeMetadataIfNeeded`.
    func seedWaitingClassicMetadataIfNeeded() {
        if subpages == nil, let cachedChildren = cachedSubpages {
            subpages = cachedChildren
        }
        hasLocalCopy = true
        if let waiting = saveCoordinator.waitingClassicContent(documentID: documentID) {
            title = waiting.title
        }
    }

    /// Updates `title` for a native-owned document and schedules a debounced native save
    /// without invoking the classic Markdown dirty/autosave funnel.
    func updateNativeTitle(_ text: String, scheduleSave: () -> Void) {
        guard !isDocumentDiscarded, !isDocumentPendingDelete else { return }
        guard title != text else { return }
        if !hasPendingNativeTitleEdit { titleBeforeNativeEdit = title }
        title = text
        hasPendingNativeTitleEdit = true
        scheduleSave()
    }

    /// Title, baseline, and whether the title holds an unconfirmed rename handed to
    /// `DocumentSaveCoordinator.enqueueReplica` when the native debounce fires or flushes.
    func nativeEnqueueInputs(
        cached: CachedDocumentContent?, draft: PendingDraft?, fallbackTitle: String
    ) -> (title: String, baseline: DraftBaseline?, titleEdited: Bool) {
        let titleEdited = hasPendingNativeTitleEdit || draft?.pendingTitle != nil
        let effectiveTitle =
            hasPendingNativeTitleEdit
            ? title
            : (draft?.pendingTitle
                ?? saveCoordinator.knownServerTitle(documentID: documentID)
                ?? cached?.title
                ?? unlessEmpty(draft?.title)
                ?? (title.isEmpty ? fallbackTitle : title))
        var baseline =
            draft?.baseline
            ?? nativeServerBaseline
            ?? cached.map {
                DraftBaseline(serverUpdatedAt: $0.serverUpdatedAt, markdown: $0.markdown, title: $0.title)
            }
        // An earlier rename may have landed since the baseline was taken: without this, renaming
        // back to the first title reads as "not renamed" and the replay drops it.
        if draft == nil,
            let serverTitle = hasPendingNativeTitleEdit
                ? titleBeforeNativeEdit : saveCoordinator.knownServerTitle(documentID: documentID)
        {
            baseline = baseline?.titled(serverTitle)
        }
        return (effectiveTitle, baseline, titleEdited)
    }

    /// A save made without the page open may not know its title and then stores "": never a title to show.
    private func unlessEmpty(_ title: String?) -> String? {
        title.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Clears `hasPendingNativeTitleEdit` once `enqueuedTitle` has been persisted to the
    /// coordinator, unless a newer edit has already superseded it.
    func markNativeTitleEnqueued(title enqueuedTitle: String) {
        if title == enqueuedTitle {
            hasPendingNativeTitleEdit = false
        }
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
        formatted: FormattedDocumentContent, leafNesting: LeafNestingOverlay
    ) {
        hasPendingNativeTitleEdit = false
        let now = Date()
        let serverCopy = serverCopyKeepingLeafNesting(
            fetched: formatted.content ?? "", overlay: leafNesting,
            known: contentCache.content(for: documentID)?.markdown)
        if let serverTitle = formatted.title {
            title = serverTitle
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
        saveCoordinator.noteContentCached()
        hasLocalCopy = true
        lastSyncedAt = now
        markAvailableAgain()
    }

    /// Whether the native route holds unsaved local work (for status captions and conflict
    /// indicators).
    func isNativeLocalContentUnsaved(sessionHasPendingSave: Bool) -> Bool {
        guard isNativeStateOwnedByCurrentUser else { return false }
        if hasPendingNativeTitleEdit || sessionHasPendingSave
            || saveCoordinator.pendingSave(documentID: documentID) != nil
        {
            return true
        }
        return saveCoordinator.storedDraft(documentID: documentID) != nil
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
