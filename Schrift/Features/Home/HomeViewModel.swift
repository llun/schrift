import Foundation

@MainActor
@Observable
final class HomeViewModel {
    var searchQuery: String = ""
    private var rawPinnedDocuments: [Document] = []
    private var listPinRevision = -1
    private var searchPinRevision = -1

    var pinnedDocuments: [Document] {
        get { pinResolvedLists.pinned }
        set { rawPinnedDocuments = newValue }
    }

    var fetchedRecentDocuments: [Document] {
        get { pinResolvedLists.recent }
        set { rawRecentDocuments = newValue }
    }

    var searchResults: [Document] {
        get {
            saveCoordinator.pins.applyingFlags(
                // The server's rows in its order, then the ones only this device found — a document
                // waiting to sync is on no server search.
                mergeSearchResults(
                    server: showsServerSearchRows ? rawSearchResults : [],
                    local: deviceSearchOwner == signedInUser.userID ? deviceSearchResults : []
                ).all,
                ownerUserID: signedInUser.userID, fetchedAt: searchPinRevision)
        }
        set { rawSearchResults = newValue }
    }

    /// The server's rows answer only the query they were fetched for, or one that refines it, and
    /// only the account that asked — as on the Search screen (`SearchViewModel.showsServerRows`).
    private var showsServerSearchRows: Bool {
        guard let searchResultsQuery else { return true }
        return searchResultsSession.ownsList(now: signedInUser.session)
            && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix(searchResultsQuery)
    }

    /// The signed-in account's id, for the inline field to search again once a re-login learns it;
    /// `pins.revision` makes it observable (`SearchViewModel.signedInUserID`).
    var signedInUserID: UUID? {
        _ = saveCoordinator.pins.revision
        return signedInUser.userID
    }

    /// Whether the document opens with no connection: its text or its replica is on this device.
    /// Asked by every row on every draw, and answered from disk, so each answer is kept until the
    /// next `load()`, which every change of connection and every return from a page asks for.
    func opensOffline(_ documentID: UUID) -> Bool {
        if let known = offlineAnswers[documentID] { return known }
        let answer =
            saveCoordinator.contentCache.hasContent(for: documentID)
            || saveCoordinator.hasLocalReplica(documentID: documentID)
        offlineAnswers[documentID] = answer
        return answer
    }
    @ObservationIgnored private var offlineAnswers: [UUID: Bool] = [:]

    private var pinResolvedLists: FavoriteOverlay {
        saveCoordinator.pins.resolve(
            pinned: rawPinnedDocuments, recent: rawRecentDocuments,
            ownerUserID: signedInUser.userID, fetchedAt: listPinRevision, fromCache: listPinRevision == -1)
    }
    /// What the server (or its cache) last said. **Never contains a locally-created
    /// document** — see `recentDocuments`.
    private var rawRecentDocuments: [Document] = []
    /// The list the screen renders: the fetched one with this device's unsynced documents
    /// merged in at read time, minus whatever the Pinned section is already showing.
    ///
    /// **Each document belongs to exactly one section.** The feed is fetched unfiltered, so the
    /// server returns pinned documents in both responses; `recentsExcludingPinned` is what keeps
    /// the same row from rendering twice, and its doc comment carries the reasoning. It runs
    /// *after* the merge below, which is free rather than load-bearing: a locally-created
    /// document is never a favorite, so the filter has nothing of its own to drop.
    ///
    /// Merging at *read* time rather than storing them together is the invariant that keeps
    /// a synthetic `Document` out of `DocumentCacheStore`. A list load replaces its array
    /// **and** its cache entry wholesale, so a synthetic row written into the cache would
    /// afterwards be indistinguishable from a real server document — with a client-minted id
    /// that every fetch 404s on. Reading `pendingCreatesVersion` here is what makes the row
    /// disappear on its own once the replay migrates it, without a list fetch.
    var recentDocuments: [Document] {
        // Memoised, because this is read several times per `DocumentListView` body — the list
        // itself, `isCurrentListKnown`, the empty-state branch — and the body re-runs on every
        // search-field keystroke. Uncached, each read costs a **full decode of every draft on
        // the device, document bodies included**, on the main actor: `pendingLocalDocuments`
        // goes through `PendingDraftStore.allDrafts()`, whose `loadAll` is all-or-nothing.
        //
        // The key is the pair that can change the answer — the fetched array and the
        // coordinator's record version. Reading `pendingCreatesVersion` here is also what
        // registers the `@Observable` dependency, so a migrated row leaves a live Home the
        // moment `removePendingCreate` runs rather than at the next successful fetch.
        // **The account is part of the key.** Re-authenticating as someone else changes who
        // may be listed without touching either of the other two, so a memo keyed only on
        // them would keep serving the previous user's documents to the new one.
        // **And so is the pinned list, in both halves.** The *read* registers the `@Observable`
        // dependency and sits above the early return so it happens on every call, which is what
        // moves a row between sections on the pin rather than at the next fetch. The *key* is
        // needed even when raw rows are value-equal: pending pins can change membership,
        // and Work Offline reseeding must preserve the durable overlay.
        let version = saveCoordinator.pendingCreatesVersion + saveCoordinator.pins.revision
        let owner = signedInUser.userID
        let pinnedIDs = pinnedDocuments.map(\.id)
        if let cached = mergedRecents, cached.version == version, cached.owner == owner,
            cached.pinnedIDs == pinnedIDs, cached.fetched == fetchedRecentDocuments
        {
            return cached.merged
        }
        let merged = recentsExcludingPinned(
            recent: mergedWithLocalDocuments(
                fetched: fetchedRecentDocuments,
                local: saveCoordinator.pendingLocalDocuments(parentID: nil, currentUserID: owner)),
            pinned: pinnedDocuments)
        mergedRecents = (version, owner, pinnedIDs, fetchedRecentDocuments, merged)
        return merged
    }

    /// Memo for `recentDocuments`. `@ObservationIgnored` so writing it from a *getter* does
    /// not register a mutation and re-invalidate the very view that just read it.
    @ObservationIgnored
    private var mergedRecents: (version: Int, owner: UUID?, pinnedIDs: [UUID], fetched: [Document], merged: [Document])?
    private var rawSearchResults: [Document] = []
    /// The matches among the documents on this device, kept apart from the server's so the two can
    /// be merged: they are on screen from the first keystroke, online as well as offline.
    private var deviceSearchResults: [Document] = []
    /// Whose documents those are: the re-login sheet can be answered by another account, and these
    /// rows carry cached body text.
    private var deviceSearchOwner: UUID?
    /// The next page of Recent past the rows loaded (`loadMoreRecent`). Pinned is one page.
    private(set) var recentCursor = PageCursor()
    /// The next page of the inline search results (`loadMoreSearchResults`).
    private(set) var searchCursor = PageCursor()
    /// The end rows. Hidden unless the rows on screen were fetched for the signed-in account
    /// (and, for search, answer the query on screen), since that is the only list a next page
    /// may be appended to.
    var recentLoadMoreState: LoadMoreState {
        recentRows.ownsList(now: signedInUser.session) ? recentCursor.state(isOffline: isOffline) : .hidden
    }
    var searchLoadMoreState: LoadMoreState {
        guard searchResultsSession.ownsList(now: signedInUser.session), let searchResultsQuery,
            searchResultsQuery == searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        else { return .hidden }
        return searchCursor.state(isOffline: isOffline)
    }
    /// The sign-in the recents rows were fetched (or re-seeded from the cache) under: the account,
    /// nil when it was unknown, and the identity epoch. While they are still the signed-in
    /// account's (`SignedInSession.ownsList`) a next page joins them and the automatic re-check
    /// fetches every loaded page again — so an unknown account still pages (a cookie handover whose
    /// `/users/me/` failed), but not across a re-login, which moves the epoch. Otherwise the
    /// re-check starts again from page 1. The epoch -1 matches no sign-in.
    private var recentRows = SignedInSession(userID: nil, epoch: -1)
    /// The sign-in rows re-seeded from the cache belong to. A stamped cache keeps its account. An
    /// unstamped one owns nothing (epoch -1): it may be an earlier sign-in's — the rows of a
    /// session whose id was never learned, re-seeded after a re-login to someone else — unless
    /// it is the very rows already on screen, which keep the session they were loaded under.
    private func reseededSession(for cachedRows: [Document]) -> SignedInSession {
        if let owner = cache.recentDocumentsOwner() { return SignedInSession(userID: owner, epoch: signedInUser.epoch) }
        if recentRows.userID == nil, cachedRows.map(\.id) == rawRecentDocuments.map(\.id) { return recentRows }
        return SignedInSession(userID: nil, epoch: -1)
    }
    /// The trimmed query the inline search rows answer, and the sign-in they were fetched under.
    private var searchResultsQuery: String?
    private var searchResultsSession = SignedInSession(userID: nil, epoch: -1)
    var isLoading = false
    /// True from the first keystroke until the search that answers it lands, so the screen
    /// does not claim "No Results" before the server has answered.
    var isSearching = false
    private var actionErrorKey: L10nKey?
    var errorKey: L10nKey? {
        get { actionErrorKey ?? (saveCoordinator.pins.hasFailure ? .options_error_toggle_favorite : nil) }
        set {
            actionErrorKey = newValue
            if newValue == nil { saveCoordinator.pins.clearFailures() }
        }
    }
    /// The server's own words about the failure behind `errorKey`, when it had any —
    /// `DocsAPIError` collapses a CSRF 403, a validation 400, and a decoding bug into the
    /// same sentence, and a self-hoster needs to tell them apart without a debugger.
    var errorDetail: String?
    private var loadFailedOffline = false
    let availability: OnlineAvailability
    var isOffline: Bool { availability.isOffline || loadFailedOffline }
    /// Transport evidence only (no Work Offline preference), for the debounced banner.
    var offlineStatusEvidence: Bool { availability.transportOfflineEvidence || loadFailedOffline }
    /// Whether the recent list is known — cached or fetched this session. The
    /// view may render the "No documents yet" empty state only for a known
    /// list: nil (never fetched) must not masquerade as a real empty result,
    /// e.g. a fresh install under Work Offline (mirrors Shared's
    /// showsDocumentList).
    private(set) var hasKnownFetchedList = false
    /// …or this device holds an unsynced document, which is itself a real answer: a fresh
    /// install in airplane mode that has created one must render that row, not the
    /// never-fetched placeholder.
    var isCurrentListKnown: Bool {
        hasKnownFetchedList || !recentDocuments.isEmpty
    }

    let client: DocsAPIClient
    let saveCoordinator: DocumentSaveCoordinator
    let cache: DocumentCacheStore
    /// Whose local documents may be listed. Nil (never signed in on this device, or signed
    /// out) withholds every record — `belongsToSession` gates listing and sending on the same
    /// test, because showing user B another user's unsynced document is the worse half of the
    /// same disclosure: B's edits would land in A's document when A signs back in.
    /// Not private: the Move picker this screen presents is built per row in the view, and must
    /// be given the same account this list was scoped by — a test-isolated store here and the
    /// process-wide default there would disagree about which local documents exist.
    let signedInUser: SignedInUserStore
    /// The Profile screen's offline copy of the account, write-through only — this view model
    /// never reads it. See `refreshSignedInUser`.
    private let cachedUser: CurrentUserCacheStore
    private let userDefaults: UserDefaults
    /// The same log the shared client records into. nil in previews and in tests that don't
    /// care, which simply means no detail is offered. Not private: the editor screens this
    /// view model pushes are handed the same log, or their detail never arrives.
    let diagnostics: APIDiagnosticsLog?
    /// Monotonic guard: a completing fetch applies its outcome only if no
    /// newer load() superseded it (latest-wins; .task refires on pop-back and
    /// races .refreshable).
    private var loadGeneration = 0
    /// When the last successful list fetch landed, for `loadIfStale()`.
    @ObservationIgnored private var freshness = LoadFreshness<OnlineAvailability.Token>()
    /// True while a passive `loadIfStale()` is awaiting `load()`; a concurrent passive call coalesces into it.
    @ObservationIgnored private var isPassiveLoadInFlight = false
    @ObservationIgnored private let now: () -> Date
    /// The debounced silent reload after a save lands that the list missed (see
    /// `observeListsOutdatedByLandedSave`); a newer landing cancels the pending one.
    @ObservationIgnored private var replayReloadTask: Task<Void, Never>?
    private var searchGeneration = 0
    /// The on-device index the inline field scans: this account's cached lists, the cached
    /// sub-pages of those documents, their cached bodies and the documents it created here that
    /// are still waiting to sync. Kept for one search session — a scan of memory per keystroke
    /// instead of a read of the caches — and dropped when the query clears or availability
    /// changes, as `SearchViewModel`'s is, or when a create is queued, since that is a document no
    /// earlier build of the index knows, or a body was cached or a download removed pages.
    @ObservationIgnored private var onDeviceSearchIndex:
        (owner: UUID?, token: OnlineAvailability.Token, creates: Int, writes: Int, entries: [LocalSearchEntry])?
    /// Documents whose deletion landed while a fetch was in flight. That fetch was issued
    /// before the DELETE and still names them, so its results are filtered through this before
    /// being applied or cached — invariant 0b, without cancelling the fetch (which would throw
    /// away every *other* row it carries, and on Home would discard a load fired from inside
    /// the sync pass that announced the deletion).
    ///
    /// **Never cleared by a fetch.** A screen can have more than one in flight, so clearing when
    /// one lands strips the others' protection mid-flight. A stale entry is inert: the revive
    /// mints a *new* local id, and the only way back for a server id is a restore from the trash,
    /// which takes it out (`documentWasRestored`). It grows by one `UUID` per landed deletion.
    private var deletedSinceLoad: Set<UUID> = []
    /// Every document whose deletion landed while this model lived, so the split view's Back and
    /// Forward forget it wherever it was deleted from.
    private(set) var deletedDocumentIDs: Set<UUID> = []

    /// Pins and unpins made on this device that a list fetch in flight does not yet know
    /// about. Unlike `deletedSinceLoad` these are **retired** as soon as a fetch agrees with
    /// them — see `applyFavoriteOverrides` for why keeping them would veto the next change
    /// made from the web.
    private var favoriteOverrides: [UUID: Bool] = [:]

    /// Moves made on this device that a list fetch in flight does not yet know about.
    ///
    /// Retired by **fetch ordering**, not by agreement — the one place `favoriteOverrides`'
    /// shape must not be copied. Each override records the `loadGeneration` current when the
    /// move landed, and any fetch issued after that supersedes it, whatever it says. See
    /// `applyMoveOverrides` for why placement, unlike a pin, cannot be retired on content.
    private var moveOverrides: [UUID: MoveOverride] = [:]

    /// Documents with a delete or pin in flight from a swipe, so a second swipe on the same
    /// row cannot double-send. Not a spinner: the row keeps drawing normally.
    private(set) var mutatingDocumentIDs: Set<UUID> = []

    /// The shared delete/pin ladder, the same one the Options sheet goes through.
    private let actions: DocumentActions

    init(
        client: DocsAPIClient,
        cache: DocumentCacheStore? = nil,
        saveCoordinator: DocumentSaveCoordinator? = nil,
        serverOrigin: String = "",
        userDefaults: UserDefaults = .standard,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        cachedUser: CurrentUserCacheStore = CurrentUserCacheStore(),
        diagnostics: APIDiagnosticsLog? = nil,
        availability: OnlineAvailability? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        self.now = now
        self.signedInUser = signedInUser
        self.cachedUser = cachedUser
        self.client = client
        // The lists are this client's server's; another server's are never shown.
        self.cache = cache ?? DocumentCacheStore(serverOrigin: client.serverOrigin)
        // `serverOrigin` reaches the coordinator only to stamp documents created on this
        // device, so a record minted against one server is never replayed into another
        // (drafts and metadata caches deliberately survive sign-out). Ignored when a
        // coordinator is injected — that caller owns its own origin.
        self.saveCoordinator =
            saveCoordinator ?? DocumentSaveCoordinator(client: client, serverOrigin: serverOrigin)
        self.userDefaults = userDefaults
        self.availability = availability ?? OnlineAvailability(userDefaults: userDefaults)
        self.diagnostics = diagnostics
        // Before the two subscriptions below, which capture `self`. Takes the *resolved*
        // coordinator, not the optional parameter.
        self.actions = DocumentActions(
            client: client, saveCoordinator: self.saveCoordinator, signedInUser: signedInUser)
        // A landed save the list cannot see for itself — a replayed offline edit, a rename that
        // reached the server after this list was fetched, a page closed before its save landed —
        // means the list `load()` last fetched is stale. Debounced so several landings cost one
        // silent refetch; an ordinary autosave of an open page never fires it.
        self.saveCoordinator.observeListsOutdatedByLandedSave(self) { [weak self] in
            guard let self else { return }
            self.replayReloadTask?.cancel()
            self.replayReloadTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self else { return }
                await self.load()
            }
        }
        // A migration re-keys a document onto its server id, after which the local row is
        // correctly withheld and the real one exists only in a server response this view model
        // has not made yet. Refetch on the event itself — see `onDocumentMigrated`.
        self.saveCoordinator.onDocumentMigrated = { [weak self] migrated in
            // nil when the resume could not fetch the document — the refetch below is then
            // the whole remedy.
            guard let self else { return }
            // Swap the real document in *first*, so the row never blinks out. A refetch alone
            // is not enough: a fresh install used offline first has no recents cache, so
            // `insertIntoListCaches` correctly declines to fabricate one and a refetch that
            // then fails would leave the document in no list at all. In-memory only — the
            // cache stays the server's to fill.
            // **Not roots-only, unlike `insertIntoListCaches`.** That rule exists because
            // Home's feed is fetched without a parent filter, so a sub-page's place in it is
            // the server's answer to give — and `Document` carries no `parentID`, so this
            // subscriber cannot tell. The divergence is bounded: this is in-memory only and
            // the `load()` on the next line replaces it with the server's own list, so a
            // wrongly-placed sub-page row survives only until the first successful fetch.
            if let migrated, !self.rawRecentDocuments.contains(where: { $0.id == migrated.id }) {
                self.rawRecentDocuments.insert(migrated, at: 0)
                self.hasKnownFetchedList = true
            }
            Task { await self.load() }
        }
        // A queued deletion that has now landed: drop the row from the lists this view model
        // is holding. `completePendingDelete` purged the caches, but these arrays are its own
        // — and leaving the row would do worse than linger, since the tombstone is gone and
        // the row would *un-strike* back into looking like a live document.
        self.saveCoordinator.observeDocumentDeleted(
            self,
            restored: { [weak self] in
                self?.deletedSinceLoad.remove($0)
                self?.deletedDocumentIDs.remove($0)
            }
        ) { [weak self] documentID in
            guard let self else { return }
            self.rawPinnedDocuments.removeAll { $0.id == documentID }
            self.rawRecentDocuments.removeAll { $0.id == documentID }
            // The inline search field on this very screen is a third list of server documents —
            // and a fourth of the ones found on this device.
            self.rawSearchResults.removeAll { $0.id == documentID }
            self.deviceSearchResults.removeAll { $0.id == documentID }
            // **A list fetch already in flight was issued before the DELETE landed**, so it
            // still names the document and would write it back — into the cache as well
            // (invariant 0b). Bumping `loadGeneration` here is the obvious move and the wrong
            // one: `load()` captures a generation, kicks `recoverDrafts()`, *then* awaits the
            // list calls, so a deletion landing in that window is fired from inside the load
            // it would be cancelling. That discards the whole fetch rather than one row —
            // list stale, `isOffline` unset, and `isLoading` stuck true, because the guarded
            // early return skips the line that clears it. Filter instead.
            self.deletedSinceLoad.insert(documentID)
            self.deletedDocumentIDs.insert(documentID)
            // **And drop any move override for it.** A promotion override carries its own
            // stored row, so it re-inserts from itself rather than from the fetch — which
            // means `deletedSinceLoad`, which filters the fetch, cannot stop it putting a
            // deleted document back on Home and into the recents cache. The generation now
            // bounds how long that could last, but a deletion landing inside that window is
            // exactly the case worth closing outright.
            self.moveOverrides[documentID] = nil
        }
        // A landed move: this screen lists the *top level*, so what matters is the direction.
        // The caches were already updated by `completeDocumentMove`; these arrays are its own.
        self.saveCoordinator.observeDocumentMoved(self) { [weak self] event in
            guard let self else { return }
            if event.newParentID == nil {
                // Promoted. Insert the row if the mover had one — `fetchedRecentDocuments` is
                // a conjunct of `recentDocuments`' memo key, so both branches invalidate it.
                if let row = event.row, !self.rawRecentDocuments.contains(where: { $0.id == row.id }) {
                    self.rawRecentDocuments.insert(row, at: 0)
                }
            } else {
                self.rawRecentDocuments.removeAll { $0.id == event.documentID }
            }
            // **Pinned and search results are deliberately left alone.** A favorite is a
            // per-user annotation the server keeps across a move, so dropping the row would
            // hide a document the next `favorite_list/` fetch puts straight back — and hiding
            // is the harmful direction, where leaving it merely means a pinned row whose
            // `depth` is stale in a field nothing reads. Search is reachability, not placement.
            //
            // Same invariant 0b as the deletion above, same answer: a fetch issued before the
            // move is folded through the override rather than cancelled.
            self.moveOverrides[event.documentID] = MoveOverride(
                newParentID: event.newParentID, row: event.row, generation: self.loadGeneration)
        }
        rawPinnedDocuments = self.cache.loadPinnedDocuments()
        if let recents = self.cache.loadRecentDocuments() {
            // Not `reseededSession(for:)`: it reads observed state, and this initializer runs
            // inside a view's body (`RootView`), where a read followed by a write of the same
            // `@Observable` property invalidates that body and rebuilds everything under it.
            // Nothing is on screen yet, so a stamped cache keeps its account and an unstamped
            // one owns nothing.
            recentRows =
                self.cache.recentDocumentsOwner().map { SignedInSession(userID: $0, epoch: signedInUser.epoch) }
                ?? SignedInSession(userID: nil, epoch: -1)
            rawRecentDocuments = recents
            hasKnownFetchedList = true
        }
    }

    var showsPinnedSection: Bool {
        !pinnedDocuments.isEmpty
    }

    /// Forgets the last successful fetch, so the next `loadIfStale()` fetches whatever the window says.
    /// For returning from a pushed screen, where a rename may be unseen: marking stale and then
    /// calling `loadIfStale()` yields exactly one fetch however many triggers also call it.
    func markListStale() {
        freshness.invalidate()
    }

    /// The passive on-appear entry: skips the fetch when the last successful one is recent and
    /// the availability token is unchanged. Everything else (pull-to-refresh, replay, migration,
    /// delete) calls `load()` and always fetches. A second passive call while one is in flight is
    /// skipped, because the first one's result answers it.
    func loadIfStale() async {
        if isPassiveLoadInFlight || freshness.isFresh(token: availability.token, at: now()) { return }
        isPassiveLoadInFlight = true
        defer { isPassiveLoadInFlight = false }
        await load()
    }

    func load(userInitiated: Bool = false) async {
        // A visible error survives a silent reload: clearing it here made a persistent failure
        // blink away and back on every revalidation. It leaves when a load succeeds (or the
        // screen goes offline, where reads are withheld), is replaced by a new error, or is
        // dismissed. A pull-to-refresh is the user asking again, so it starts clean.
        if userInitiated { clearError() }
        offlineAnswers = [:]
        loadGeneration += 1
        let generation = loadGeneration
        let pinRevision = saveCoordinator.pins.revision
        let loadSession = signedInUser.session
        let pinOwner = loadSession.userID

        // "Work offline" preference (Profile > Preferences): serve cached
        // documents and never hit the network.
        if availability.isOffline {
            listPinRevision = -1
            rawPinnedDocuments = cache.loadPinnedDocuments()
            let cachedRecents = cache.loadRecentDocuments()
            // Don't clobber a just-migrated in-memory row with a nil cache. `runCreatePass`
            // reads no `workOffline` gate, so a replay *does* run in this mode — and on a
            // fresh install `insertIntoListCaches` correctly declines to write a cache that
            // was never fetched, so this assignment would drop the document that just synced
            // out of every list, with no way back while the toggle is on.
            if let cachedRecents {
                recentRows = reseededSession(for: cachedRecents)
                rawRecentDocuments = cachedRecents
            }
            hasKnownFetchedList = cachedRecents != nil
            loadFailedOffline = false
            clearLoadError()
            isLoading = false
            return
        }

        // One read decides both halves of the silent-vs-loud policy: spinner
        // and error may only appear when the list has no local copy. Pinned
        // rows are visible whenever the pinned section renders, so they count
        // toward "rows on screen" and rightly suppress the first-run spinner.
        let hasCachedList = cache.loadRecentDocuments() != nil
        hasKnownFetchedList = hasCachedList
        let visiblePinnedCount = showsPinnedSection ? pinnedDocuments.count : 0
        isLoading = shouldShowLoadingPlaceholder(
            hasCachedList: hasCachedList,
            visibleRowCount: visiblePinnedCount + recentDocuments.count
        )

        // Replay any drafts stranded by a previous session (runs once).
        let coordinator = saveCoordinator
        Task { await coordinator.recoverDrafts() }

        let availabilityToken = availability.token
        let marker = diagnostics?.marker()
        do {
            async let pinnedFetch = client.favoriteDocuments()
            async let recentPage = client.listDocuments(
                isFavorite: nil,
                isCreatorMe: nil,
                ordering: "-updated_at"
            )
            let fetchedPinned = try await pinnedFetch
            let recentResponse = try await recentPage
            guard generation == loadGeneration else { return }
            guard availability.permitsResponse(for: availabilityToken) else {
                isLoading = false
                return
            }
            // The automatic re-check fetches again every page Recent had loaded, in order, so the
            // rows beyond the first 20 stay and are current. A pull to refresh, or rows that are not
            // this sign-in's, start again from page 1. It claims the cursor first, so a next page in
            // flight is dropped rather than joining rows about to be replaced.
            let isReCheck = !userInitiated && recentRows.ownsList(now: loadSession)
            let pages = isReCheck ? recentCursor.pagesToRefetch(holding: rawRecentDocuments.count) : 1
            let reCheckGeneration = isReCheck ? recentCursor.beginRefetch() : nil
            // Every exit that does not `restart` the cursor gives it back as it was, so a superseded
            // re-check cannot leave the end row stuck on placeholders.
            defer { if let reCheckGeneration { recentCursor.endRefetch(generation: reCheckGeneration) } }
            let fetched = await fetchFollowingPages(
                after: recentResponse, through: pages,
                isCurrent: { generation == loadGeneration && loadSession.ownsList(now: signedInUser.session) }
            ) { page in
                try await client.listDocuments(isFavorite: nil, isCreatorMe: nil, ordering: "-updated_at", page: page)
            }
            // All or nothing: cut short (a tab switch cancels this task, a later page failed, a pull
            // or another account took over), the rows, cache and freshness stay as they were; a next
            // page that was in flight when the re-check began was dropped and loads again when seen.
            guard let refetch = fetched else {
                if generation == loadGeneration { isLoading = false }
                return
            }
            guard generation == loadGeneration else { return }
            guard availability.permitsResponse(for: availabilityToken) else {
                isLoading = false
                return
            }
            // Anything deleted while this was in flight is dropped before it can be applied or
            // cached — the fetch predates the DELETE and cannot know.
            let pinned = stablePinnedOrder(fetchedPinned.filter { !deletedSinceLoad.contains($0.id) })
            let recent = refetch.rows.filter { !deletedSinceLoad.contains($0.id) }
            // …and a pin made here while this was in flight is folded back in, for the same
            // reason and by the same rule: filter, never cancel. Retiring the confirmed
            // overrides happens inside this guard, so only the winning fetch may retire one.
            let overlaid = applyFavoriteOverrides(pinned: pinned, recent: recent, overrides: favoriteOverrides)
            for documentID in overlaid.confirmed { favoriteOverrides[documentID] = nil }
            // …and so is a move — but retired on *ordering* rather than on agreement, which is
            // where its terms differ from the pin overlay's. Applied to the recents feed only:
            // a move changes placement, and neither the pinned list nor the shared one is
            // about that.
            let moved = applyMoveOverrides(
                recent: overlaid.recent, overrides: moveOverrides, generation: generation)
            for documentID in moved.confirmed { moveOverrides[documentID] = nil }
            let recents = moved.recent
            recentCursor.restart(afterPages: refetch.pages, hasMore: refetch.hasMore)
            recentRows = loadSession
            listPinRevision = pinRevision
            // Only assign what changed: an identical refresh must not invalidate every reader
            // of these arrays (and the `recentDocuments` memo with them) for no visible reason.
            if rawPinnedDocuments != overlaid.pinned { rawPinnedDocuments = overlaid.pinned }
            if rawRecentDocuments != recents { rawRecentDocuments = recents }
            let cacheProjection = saveCoordinator.pins.resolve(
                pinned: overlaid.pinned, recent: recents, ownerUserID: signedInUser.userID,
                fetchedAt: pinRevision, includePending: false)
            // Stamped with the account this load ran under, so a reader that must not cross
            // accounts (the editor's `[[` picker) can tell these rows from a previous user's.
            cache.savePinnedDocuments(cacheProjection.pinned, fetchedFor: pinOwner)
            cache.saveRecentDocuments(cacheProjection.recent, fetchedFor: pinOwner)
            saveCoordinator.pins.didCacheFreshLists(
                pinned: overlaid.pinned, recent: moved.recent, ownerUserID: pinOwner, fetchedAt: pinRevision)
            hasKnownFetchedList = true
            loadFailedOffline = false
            clearLoadError()
            freshness.noteSuccess(token: availabilityToken, at: now())
        } catch {
            guard generation == loadGeneration else { return }
            // **A cancelled load is not a failed one.** `URLSession` answers a cancelled task with
            // `URLError.cancelled`, which the client wraps as `.network` like any transport error,
            // so this used to read as "offline" and, on a pull-to-refresh, as "Couldn't load
            // documents" — on a working connection. Nothing was learned about the server or the
            // list, so leave both exactly as they were.
            if Task.isCancelled {
                isLoading = false
                return
            }
            guard availability.permitsResponse(for: availabilityToken) else {
                isLoading = false
                return
            }
            // **Re-seed from the cache.** A migration writes the real document into it
            // (`insertIntoListCaches`) and then drops the record, so if the refetch that
            // follows fails — a flaky reconnect being exactly the profile here — the row is in
            // neither list and pull-to-refresh fails too, leaving it invisible until relaunch.
            // The cache already holds the answer; the only reason it was not being read is
            // that the online path re-seeds nowhere but `init`.
            if let cachedRecents = cache.loadRecentDocuments() {
                recentRows = reseededSession(for: cachedRecents)
                rawRecentDocuments = cachedRecents
                hasKnownFetchedList = true
            }
            // A transport failure can explain this failed load, but HTTP errors
            // must never disable server controls as though the path were offline.
            let failed = (error as? DocsAPIError) != .sessionExpired
            if case .network = error as? DocsAPIError {
                loadFailedOffline = true
            } else {
                loadFailedOffline = false
            }
            // Silent when the list has a cached copy to fall back on (offline
            // reading); loud on a true first run — pinned rows are no evidence
            // for it — or an explicit pull-to-refresh.
            let hasVisibleLocalRows = !rawPinnedDocuments.isEmpty || !recentDocuments.isEmpty
            if failed, userInitiated || (!hasCachedList && !(loadFailedOffline && hasVisibleLocalRows)) {
                errorKey = .home_error_load
                errorDetail = requestFailureDetail(after: marker, in: diagnostics)
            }
        }

        if generation == loadGeneration {
            isLoading = false
        }
    }

    /// The next page of Recent, when its end row scrolls into view or Try again is tapped.
    /// Nothing offline (Work Offline included), past the last page, while one is in flight, or
    /// unless the rows are still the signed-in account's (`SignedInSession.ownsList`; checked again
    /// on landing, with the rows unchanged). The
    /// new rows go through page 1's filters (deletions, pin and move overrides, pin flag reads),
    /// repeats are dropped, and the whole list is cached. A failure marks the end row, never
    /// `errorKey`; a page that lands after the list started again from page 1 is dropped.
    func loadMoreRecent() async {
        let rows = recentRows
        let owner = rows.userID
        guard !isOffline, rows.ownsList(now: signedInUser.session), let cursorGeneration = recentCursor.begin()
        else { return }
        let page = recentCursor.nextPage
        let generation = loadGeneration
        let pinRevision = saveCoordinator.pins.revision
        let availabilityToken = availability.token
        let response: PaginatedResponse<Document>
        do {
            response = try await client.listDocuments(
                isFavorite: nil, isCreatorMe: nil, ordering: "-updated_at", page: page)
        } catch {
            recentCursor.fail(generation: cursorGeneration)
            return
        }
        // The account, or the rows' sign-in, changed while it was in flight.
        guard availability.permitsResponse(for: availabilityToken), recentRows == rows,
            rows.ownsList(now: signedInUser.session)
        else {
            recentCursor.abandon(generation: cursorGeneration)
            return
        }
        guard recentCursor.land(generation: cursorGeneration, hasMore: response.next != nil) else { return }
        var added = response.results.filter { !deletedSinceLoad.contains($0.id) }
        // Flags only, as for search results: retiring an override is page 1's call.
        for (documentID, isFavorite) in favoriteOverrides {
            added = applyingFavoriteFlag(added, documentID: documentID, isFavorite: isFavorite)
        }
        // A move that landed after this request was issued; a promoted row it re-inserts is
        // already listed and dropped as a repeat below.
        added = applyMoveOverrides(recent: added, overrides: moveOverrides, generation: generation).recent
        rawRecentDocuments = appendingPage(added, to: rawRecentDocuments)
        saveCoordinator.pins.didReadFlags(added, ownerUserID: owner, fetchedAt: pinRevision)
        let cacheProjection = saveCoordinator.pins.resolve(
            pinned: rawPinnedDocuments, recent: rawRecentDocuments, ownerUserID: owner,
            fetchedAt: listPinRevision, includePending: false)
        cache.saveRecentDocuments(cacheProjection.recent, fetchedFor: owner)
    }

    /// The next page of the inline search results, by the same rules as `loadMoreRecent`; dropped
    /// when another search began or the query changed while it was in flight.
    func loadMoreSearchResults() async {
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows = searchResultsSession
        let owner = rows.userID
        guard searchLoadMoreState != .hidden, let cursorGeneration = searchCursor.begin() else { return }
        let page = searchCursor.nextPage
        let generation = searchGeneration
        let pinRevision = saveCoordinator.pins.revision
        let availabilityToken = availability.token
        let response: PaginatedResponse<Document>
        do {
            response = try await client.searchDocuments(query: trimmed, page: page)
        } catch {
            searchCursor.fail(generation: cursorGeneration)
            return
        }
        guard generation == searchGeneration, availability.permitsResponse(for: availabilityToken),
            searchResultsSession == rows, rows.ownsList(now: signedInUser.session), searchResultsQuery == trimmed,
            searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        else {
            searchCursor.abandon(generation: cursorGeneration)
            return
        }
        guard searchCursor.land(generation: cursorGeneration, hasMore: response.next != nil) else { return }
        var added = response.results.filter { !deletedSinceLoad.contains($0.id) }
        for (documentID, isFavorite) in favoriteOverrides {
            added = applyingFavoriteFlag(added, documentID: documentID, isFavorite: isFavorite)
        }
        rawSearchResults = appendingPage(added, to: rawSearchResults)
        saveCoordinator.pins.didReadFlags(added, ownerUserID: owner, fetchedAt: pinRevision)
    }

    /// Explicit pull-to-refresh: unlike the passive on-appear revalidation it
    /// surfaces failures instead of swallowing them behind cached rows.
    func refresh() async {
        // The user's own "something looks wrong" gesture, and a session whose identity was
        // dropped is exactly that: their local-only documents are missing from the list they
        // are pulling on. See `refreshSignedInUserIfUnknown`.
        await refreshSignedInUserIfUnknown()
        await load(userInitiated: true)
    }

    /// Auto-sync trigger for reconnect / foreground. Keeps the coordinator access
    /// inside the view model (like `load()`'s `recoverDrafts()`), so the view never
    /// drives networking/persistence directly.
    func syncPendingDrafts() async {
        // The passive half of the same recovery: reconnect and foreground are when a session
        // left without an identity should re-ask. **Before the replay**: the passes authorise on
        // a live `/users/me/` of their own but read drafts through `SignedInUserStore`, and they
        // change nothing while the two disagree — so asking first is what lets this trigger make
        // progress after an unconfirmed handover or a blip. Each pass still fetches the same
        // answer again, so a reconnect with pending work can send several identical requests.
        //
        // **A re-learn is followed by a load, and `refreshSignedInUser` does it.** `SignedInUserStore`
        // is deliberately neither `@Observable` nor cached, so reading it registers no SwiftUI
        // dependency: learning the id un-hides this device's local rows in `recentDocuments` without
        // invalidating anything that would draw them. That is the same trap this function's own
        // comment below describes for a migrated row — the reconnect edge calls only this and
        // foreground follows it with a freshness-gated `loadIfStale()` rather than `load()` — so
        // it takes the same answer, inside the learning call so every caller gets it. Gated on
        // having actually learned something, which is rare, rather than on having asked.
        //
        // It can therefore double up with the `onDocumentMigrated` load below when the identity
        // was unknown and the replay then migrates a create — both are generation-guarded and
        // latest-wins, so that costs one redundant list fetch, not a wrong list. Note `load()` also clears any undismissed error banner, which is new on
        // the foreground path but identical to what the migrated-row load already does.
        await refreshSignedInUserIfUnknown()
        await saveCoordinator.syncPendingDrafts()
        // **A migrated document must not vanish from a live Home.** The replay drops the
        // record, so the local row is correctly withheld the instant it migrates — but the
        // *real* row only exists in `fetchedRecentDocuments`, which still holds the fetch from
        // before the document was created. Nothing else reloads unconditionally: the reconnect
        // edge calls this and not `load()`, foreground's `loadIfStale()` skips inside its 30 s
        // window, `insertIntoListCaches` writes only the cache, and the list's own `.task` does
        // not re-run on pop-back. So the user watches their document disappear from the screen,
        // until a pull-to-refresh brings it back.
        //
        // The refetch itself hangs off `onDocumentMigrated`, not off this call: two of the
        // four things that start a create pass never come through here (`recoverDrafts` at
        // launch, and `releaseOpenEditor` when an editor closes — the designed completion
        // path, and the only one on iPad), and an overlapping trigger is coalesced into a
        // no-op that returns before the migration happens.
    }

    /// The inline field's search. The documents on this device are matched first, at once and
    /// without a request — online as well as offline, so the list has rows before the server
    /// answers and a document waiting to sync is found. Online the server is asked after the
    /// debounce and its rows are merged in by `searchResults`.
    func search() async {
        searchGeneration += 1
        let generation = searchGeneration
        let pinRevision = saveCoordinator.pins.revision
        let searchSession = signedInUser.session
        let pinOwner = searchSession.userID
        let availabilityToken = availability.token
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            rawSearchResults = []
            deviceSearchResults = []
            searchResultsQuery = nil
            isSearching = false
            // The on-device index is a search session's, not the app's: a cleared query reads the
            // caches again, so a page opened or cached since is found.
            onDeviceSearchIndex = nil
            if errorKey == .home_error_search { clearError() }
            return
        }
        // A server search's failure says nothing about the device's own results.
        if errorKey == .home_error_search { clearError() }
        // An answer is coming — this device's at once, the server's after the debounce — so with
        // nothing to show yet the screen draws placeholders from the first keystroke rather than a
        // "No Results" flash. Offline too: reading the caches takes a moment.
        isSearching = true
        defer { if generation == searchGeneration { isSearching = false } }
        await searchOnDevice(trimmed, generation: generation)
        guard !availability.isOffline else { return }
        // Debounce: `.task(id:)` cancels this on every keystroke, and a newer one supersedes it, so
        // only the last keystroke's query is sent.
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard generation == searchGeneration, availability.permitsResponse(for: availabilityToken), !Task.isCancelled,
            searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
        else { return }
        let marker = diagnostics?.marker()
        do {
            let page = try await client.searchDocuments(query: trimmed)
            // The same query asked again for the same sign-in (a typo backspaced, a reconnect)
            // fetches again every page it had loaded; another query starts again from page 1.
            // Nothing is reset when a search starts: `searchLoadMoreState` hides the end row while
            // the rows answer another query, and `loadMoreSearchResults` drops its page.
            let isCurrent = {
                generation == self.searchGeneration
                    && self.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
            }
            // All or nothing, as for Recent: cut short, the rows already shown stay as they were.
            guard
                let refetch = await fetchFollowingPages(
                    after: page,
                    through: searchResultsQuery == trimmed && searchResultsSession.ownsList(now: searchSession)
                        ? searchCursor.pagesToRefetch(holding: rawSearchResults.count) : 1,
                    isCurrent: isCurrent
                ) { next in
                    try await client.searchDocuments(query: trimmed, page: next)
                },
                isCurrent(), availability.permitsResponse(for: availabilityToken), !Task.isCancelled
            else { return }
            let fetched = refetch.rows.filter { !deletedSinceLoad.contains($0.id) }
            var results = fetched
            // The inline results are the same documents the two lists above show, so a pin
            // made here has to reach them too or the same row reads as pinned in one section
            // and not in another on the same screen. Flags only — search results have no
            // membership to correct.
            for (documentID, isFavorite) in favoriteOverrides {
                results = applyingFavoriteFlag(results, documentID: documentID, isFavorite: isFavorite)
            }
            searchPinRevision = pinRevision
            rawSearchResults = results
            searchCursor.restart(afterPages: refetch.pages, hasMore: refetch.hasMore)
            searchResultsQuery = trimmed
            searchResultsSession = searchSession
            // A search that succeeds retires its own earlier failure; other errors stay.
            if errorKey == .home_error_search { clearError() }
            saveCoordinator.pins.didReadFlags(fetched, ownerUserID: pinOwner, fetchedAt: pinRevision)
        } catch {
            guard generation == searchGeneration, availability.permitsResponse(for: availabilityToken),
                !Task.isCancelled, searchQuery.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed
            else { return }
            errorKey = .home_error_search
            errorDetail = requestFailureDetail(after: marker, in: diagnostics)
        }
    }

    /// The device half of `search()`: matches `trimmed` against the documents on this device, off
    /// the main actor, and installs the rows unless a newer search began meanwhile. Offline these
    /// are the whole answer, so the server's rows and pages go with them.
    private func searchOnDevice(_ trimmed: String, generation: Int) async {
        let owner = signedInUser.userID
        let entries = await onDeviceEntries(for: owner)
        guard generation == searchGeneration, !Task.isCancelled else { return }
        let scan = Task.detached(priority: .userInitiated) {
            localSearchResults(query: trimmed, entries: entries)
        }
        let found = await scan.value
        guard generation == searchGeneration, !Task.isCancelled else { return }
        searchPinRevision = saveCoordinator.pins.revision
        deviceSearchResults = found.filter { !deletedSinceLoad.contains($0.id) }
        deviceSearchOwner = owner
        guard availability.isOffline else { return }
        // These rows have no server pages behind them: no Load more, and a server row still in
        // flight from before going offline is dropped rather than kept beside them.
        rawSearchResults = []
        searchResultsQuery = nil
        searchCursor.restart(afterPages: 1, hasMore: false)
    }

    /// The documents this device holds that `owner` is known to see — Home's cached lists for
    /// that account, their cached sub-pages, the pages it downloaded for offline, their cached
    /// bodies, and the documents it created here that are still waiting to sync — as the entries
    /// the on-device matcher ranks. The same
    /// set the pushed Search screen searches, plus those unsynced documents, which no server
    /// search can return. The cache is not cleared on sign-out, so it is only ever read through the
    /// account-scoped accessors.
    private func onDeviceEntries(for owner: UUID?) async -> [LocalSearchEntry] {
        guard let owner else { return [] }
        let token = availability.token
        let creates = saveCoordinator.pendingCreatesVersion
        let writes = saveCoordinator.contentCacheWrites
        if let onDeviceSearchIndex, onDeviceSearchIndex.owner == owner, onDeviceSearchIndex.token == token,
            onDeviceSearchIndex.creates == creates, onDeviceSearchIndex.writes == writes
        {
            return onDeviceSearchIndex.entries
        }
        let documents =
            cache.documents(fetchedFor: owner)
            + saveCoordinator.pendingLocalDocuments(parentID: nil, currentUserID: owner)
            + saveCoordinator.pendingLocalDocumentsByParent(currentUserID: owner).values.flatMap { $0 }
        let children = saveCoordinator.childrenCache.children(ofParents: Set(documents.map(\.id)))
        // Reading every cached body is file work: off the main actor, as the Search screen does.
        let readContents = saveCoordinator.contentCache.allContentsReader()
        let downloaded = saveCoordinator.contentCache.offlineLibrary?.pages ?? []
        let entries = await Task.detached(priority: .userInitiated) {
            localSearchEntries(documents: documents + children + downloaded, contents: readContents())
        }.value
        onDeviceSearchIndex = (owner, token, creates, writes, entries)
        return entries
    }

    /// Learn (or re-learn) which account this session belongs to, and persist it.
    ///
    /// Offline creation needs the id when there is no network to ask for it, so it is stored
    /// rather than fetched on demand. **Re-run it after re-authentication**, not only at
    /// launch: the sheet can be answered by a *different* account, and a stale id would list
    /// the previous user's unsynced documents to the new one — who could then type into them,
    /// with the edits eventually POSTed into the first user's account when they sign back in.
    /// That is exactly the disclosure `belongsToSession` exists to prevent, reached through
    /// the one writer that was not being refreshed.
    ///
    /// Best-effort: a failure leaves whatever the last successful fetch stored, which is the
    /// conservative direction — the *send* half re-checks against a live `/users/me/` anyway.
    func refreshSignedInUser() async {
        let epoch = signedInUser.epoch
        guard let user = try? await client.currentUser() else { return }
        // The session changed hands during the request: the answer is the previous account's.
        guard signedInUser.epoch == epoch else { return }
        let previousOwner = signedInUser.userID
        signedInUser.remember(user.id)
        if let id = user.id { saveCoordinator.fileWaitingDrafts(of: id) }
        // Unconditional: a sign-in now remembers the new id before this runs.
        saveCoordinator.pins.sessionIdentityDidChange()
        // Same response, one more consumer: Profile shows this account from disk when there is
        // no network, and a user who never opens Profile while online would otherwise have
        // nothing cached to show. `ProfileViewModel` also write-throughs on its own fetch;
        // both are idempotent.
        cachedUser.remember(user)
        // A launch/reconnect may have skipped replay while identity was unknown.
        // Learning it is the trigger that resumes the account-scoped pin queue.
        await saveCoordinator.syncPendingPins()
        // **A newly learned id has to be followed by a load.** `load()` captures the account it
        // runs under when it *starts*, and on a fresh sign-in the list's first load races this
        // very call (`RootView`'s `.task` runs it concurrently), so it can capture no owner and
        // save both lists unstamped — which the editor's `[[` picker treats as nobody's, and
        // offers no Home documents until something else reloads. This load starts with the id
        // known, supersedes the racing one (latest wins) and re-stamps the cache. Gated on the
        // id actually changing, so the ordinary launch with a known account costs nothing.
        // Callers that load next anyway (`refresh()`, `reauthenticated()`) pay one redundant
        // fetch, only on the rare change.
        if previousOwner != user.id { await load() }
        // And the drafts: an edit parked under this account while another was signed in is
        // only replayable now that the account is known.
        await saveCoordinator.syncPendingDrafts()
    }

    /// Ask who this session belongs to, but only when nothing on the device knows. Learning the
    /// id is all this does; the reload that a newly learned id needs happens in
    /// `refreshSignedInUser()`, which both callers reach through this function.
    ///
    /// Failing closed is right; *staying* closed is not. `SessionStore.noteSessionCookiesReplaced`
    /// deliberately leaves the identity unknown when a login hands its cookies over and the
    /// confirming `/users/me/` then fails — and the sheet often completes unattended, so an
    /// ordinary transient blip reaches that state with the *same* account signed in. The only
    /// other writers run at launch, after a **successful** re-auth, and on a Profile visit — none
    /// of which a user sitting on Home will hit — so without a retry the state would persist
    /// until the app was relaunched or Profile happened to be visited:
    /// meanwhile every document created offline on this device is listed to nobody
    /// (`pendingLocalDocuments` filters on a nil owner) and all three create affordances refuse
    /// to mint another — Home's `+`, `EditorViewModel.addSubpage` and `PagesTreeViewModel
    /// .addPage`, which matters because neither of the latter two screens can reach this from
    /// its own UI. The guard means it costs a request only while the answer is missing.
    ///
    /// Hung off `refresh()` and `syncPendingDrafts()` — pull-to-refresh, reconnect, foreground
    /// — and deliberately **not** off `load()`, which is the wrong place twice over. It is the
    /// passive on-appear path, so a per-appearance `/users/me/` is more traffic than the rare
    /// case warrants; and it is instrumented by tests that gate on *the first GET a load makes*
    /// while blocking `MockURLProtocol`'s single delivery thread, so inserting a request ahead
    /// of the list fetches stalls that thread and cascades into every test after it. The paths
    /// kept here are the ones that mean "catch up", which is exactly this.
    ///
    /// **Work Offline is honoured here, and the guard has to live in this function.** It runs
    /// ahead of `load()`, so `load()`'s own early return cannot cover it. The identity guard above
    /// runs first, so this withholds only a pull made while the answer is *unknown* — which in
    /// this mode is every such pull, since nothing arrives to make it known, each one parking
    /// the spinner on a `/users/me/` carrying cookies the user asked not to send. `HomeViewModel` is one of the three view models `docs/standards/persistence.md` names as honouring the
    /// preference, and `createDocument` withholds its POST for the same reason.
    ///
    /// Scope it accurately, though: the preference is **not** app-wide, and this guard does not
    /// make it so. `RootView`'s launch task and `ProfileViewModel.load` both fetch `/users/me/`
    /// without reading it, so the id is still learned on the next launch or Profile visit — a
    /// pre-existing porousness this does not widen, and the thing that keeps the withheld retry
    /// from stranding anyone. What it *does* cost is real and worth knowing: inside the mode a
    /// dropped identity has no in-Home remedy any more. Local rows stay hidden and `+` answers
    /// "Couldn't create a document" every time, until a relaunch, a Profile visit, or turning
    /// the preference off and pulling again — and none of that is discoverable from the error.
    /// Accepted rather than fixed by asking anyway: the mode's whole promise is that a read
    /// path does not reach the network.
    ///
    /// It does **not** reach the queued-photo save hold, which is worth stating because the
    /// obvious reading is that it does. A photo in the same window renders
    /// `PendingAttachmentDisplay.unattributable`, which offers no Remove — so the *card's* way
    /// out of `markdownReferencesPendingAttachment`'s hold is withheld (backspacing the block
    /// away still clears it, at the cost of the photo). The automatic one is
    /// not: `runAttachmentPass` takes its account from a live `/users/me/` rather than from
    /// `SignedInUserStore`, and the coordinator reads no `workOffline` preference at all, so it
    /// uploads and rewrites the placeholder regardless of what this store knows. The hold
    /// therefore clears itself whenever the upload can happen, exactly as for any queued photo,
    /// and only a genuinely unreachable server parks it — which is the ordinary offline case and
    /// nothing to do with this window.
    ///
    /// On `refresh()` this does serialize an extra round trip ahead of the list fetches, and
    /// the state it recovers from is reached by a flaky network in the first place — so a
    /// pull-to-refresh in that state can spend two timeouts before the offline banner appears
    /// where it used to spend one. Accepted: it happens only while the identity is missing.
    /// For the same reason it is *not* coalesced against a concurrent call — foreground and
    /// reconnect can fire together, and both will ask before either answer lands. Bounded at
    /// three (a pull-to-refresh can join them), self-limiting — the next caller finds the id
    /// known — and latest-wins on the loads that follow, so the cost is redundant traffic
    /// rather than a wrong list.
    private func refreshSignedInUserIfUnknown() async {
        guard signedInUser.userID == nil else { return }
        guard !userDefaults.bool(forKey: "schrift.workOffline") else { return }
        await refreshSignedInUser()
    }

    /// Whether this document's deletion is queued and unsent, so its row draws struck through
    /// and its tap offers the undo instead of opening it.
    ///
    /// Scoped to the signed-in account (`isListablePendingDelete`, never the unscoped
    /// protective predicate): tombstones survive sign-out and these caches are neither
    /// account-scoped nor cleared, so an unscoped answer would strike one user's document
    /// through another's list and offer them a button that cancels a deletion they never made.
    ///
    /// The coordinator reads `pendingDeletesVersion` first, so a SwiftUI body calling this
    /// registers the dependency and re-renders the moment a deletion is queued or undone.
    func isDeletePending(_ document: Document) -> Bool {
        saveCoordinator.isListablePendingDelete(
            documentID: document.id, currentUserID: signedInUser.userID)
    }

    /// Cancel a queued deletion. Kicks the sync funnel as well: a draft this document had was
    /// suppressed while the tombstone stood, and undoing is exactly when it becomes replayable
    /// again — waiting for an unrelated foreground or reconnect would leave it stalled.
    func undoPendingDelete(_ document: Document) {
        saveCoordinator.cancelPendingDelete(documentID: document.id)
        Task { await saveCoordinator.syncPendingDrafts() }
    }

    /// Whether this row is a document created here that the server has not seen yet.
    func isLocalDocument(_ document: Document) -> Bool {
        saveCoordinator.isPendingCreate(documentID: document.id)
    }

    /// Whether deleting this row also throws away sub-pages that exist nowhere else, so the
    /// confirmation can say so.
    func hasLocalSubpages(_ document: Document) -> Bool {
        actions.hasLocalSubpages(document.id)
    }

    /// Delete a document from its list row.
    ///
    /// **Nothing here removes the row**, deliberately. A landed deletion is announced by the
    /// coordinator and this view model's own `observeDocumentDeleted` handler — registered in
    /// `init` — is the single writer that drops it from `pinnedDocuments`,
    /// `fetchedRecentDocuments` and `searchResults` and records it in `deletedSinceLoad`. Two
    /// writers for the same fact is how the two get to disagree.
    ///
    /// A *queued* deletion needs nothing either: `recordPendingDelete` bumps
    /// `pendingDeletesVersion`, which the row's `isDeletePending` read in the view body
    /// depends on, so it strikes through on its own.
    ///
    /// A **locally-created** document is announced by nothing — there is no server id to
    /// announce — but `discardPendingWork` bumps `pendingCreatesVersion`, which invalidates
    /// `recentDocuments`' memo, so its synthetic row leaves the same way it arrived.
    func deleteDocument(_ document: Document) async {
        guard !mutatingDocumentIDs.contains(document.id) else { return }
        clearError()
        mutatingDocumentIDs.insert(document.id)
        defer { mutatingDocumentIDs.remove(document.id) }
        let marker = diagnostics?.marker()
        switch await actions.delete(documentID: document.id) {
        case .deleted, .queued:
            break
        case .failed:
            errorKey = .options_error_delete
            errorDetail = requestFailureDetail(after: marker, in: diagnostics)
        }
    }

    /// Pin or unpin from a list row.
    ///
    /// Withheld for a document the server has never seen: there is no
    /// `documents/{local-uuid}/favorite/` route, so the request would 404 and
    /// `retryableSaveFailure` rightly refuses to retry it. The view withholds the action too;
    /// this is the backstop, and it mirrors `OptionsSheetView`'s own `!isLocalDocument` gate.
    func toggleFavorite(_ document: Document) async {
        guard !mutatingDocumentIDs.contains(document.id), !isLocalDocument(document) else { return }
        clearError()
        let marker = diagnostics?.marker()
        let current = saveCoordinator.pins.desiredValue(
            for: document.id, fallback: document.isFavorite, ownerUserID: signedInUser.userID)
        switch await actions.setFavorite(
            documentID: document.id, isFavorite: !current, row: document, isOffline: availability.isOffline)
        {
        case .queued:
            break  // The shared, scoped overlay already renders this intent everywhere.
        case .changed(let isFavorite):
            applyFavoriteChange(document, isFavorite: isFavorite)
        case .failed:
            errorKey = .options_error_toggle_favorite
            errorDetail = requestFailureDetail(after: marker, in: diagnostics)
        }
    }

    /// Reflect a landed pin/unpin across every list this screen holds, without a reload.
    ///
    /// Three lists show the same server documents — the Pinned section, the recents feed and
    /// the inline search results — and all three render `DocRow(pinned: document.isFavorite)`,
    /// so a mutation reaching only one of them shows the user a document that is pinned in one
    /// place and not in another on the same screen.
    ///
    /// A reload instead of this would cost two round trips for a bit the client already knows,
    /// re-run `recoverDrafts()`, re-derive `isOffline` and possibly flash a skeleton — and it
    /// would not even remove the race, since a slower pre-pin fetch already in flight still
    /// wins. The override below is needed either way, at which point the reload buys nothing.
    private func applyFavoriteChange(_ document: Document, isFavorite: Bool) {
        rawRecentDocuments = applyingFavoriteFlag(
            rawRecentDocuments, documentID: document.id, isFavorite: isFavorite)
        rawSearchResults = applyingFavoriteFlag(
            rawSearchResults, documentID: document.id, isFavorite: isFavorite)

        if isFavorite {
            if !rawPinnedDocuments.contains(where: { $0.id == document.id }) {
                var copy = document
                copy.isFavorite = true
                rawPinnedDocuments.insert(copy, at: 0)
            }
        } else {
            rawPinnedDocuments.removeAll { $0.id == document.id }
        }
        // The recents *order* is deliberately untouched: that list is `-updated_at`, and
        // whether the server bumps `updated_at` on a favorite is its answer to give.

        favoriteOverrides[document.id] = isFavorite
        cache.setFavorite(document.id, isFavorite: isFavorite, document: document)
    }

    /// Mint a document that exists only on this device. Nil when nobody is known to own it —
    /// `createLocalDocument` takes a non-optional owner, and a record nothing can attribute is
    /// kept and protected but listed to nobody and replayed never, so minting one would create
    /// a document the user can never see again. Failing closed with the ordinary error is the
    /// honest outcome; it needs one successful `/users/me/` ever, on any launch.
    ///
    /// Nil too when no server setup is saved: there is no
    /// collaboration org to seed a replica from, so it shows `create.needs_online` rather than
    /// mint a classic draft the old editor would own.
    private func createLocalDocument() -> Document? {
        guard let ownerUserID = signedInUser.userID else {
            errorKey = .home_error_create
            return nil
        }
        // With the native editor on but no cached server config there is no collaboration org
        // to seed a replica from, and a classic draft would be the old editor's page.
        if saveCoordinator.localCreateNeedsServerSetup {
            errorKey = .create_needs_online
            return nil
        }
        // A new page has **no** title: the server, every list and the editor's header show the
        // localized "Untitled document" for a blank one, where an English title here would be
        // whatever language this build happened to ship in.
        return saveCoordinator.createLocalDocument(
            title: "", parentID: nil, ownerUserID: ownerUserID)
    }

    /// True from the moment `createDocument` starts until it returns. The `+` is disabled
    /// while set, and a second call is refused outright: a POST that hangs for the transport
    /// timeout otherwise lets every further tap mint its own "Untitled" document.
    private(set) var isCreatingDocument = false

    func createDocument() async -> Document? {
        // One create at a time. Refused before `clearError()` so a stray tap cannot wipe the
        // message of the create still in flight.
        guard !isCreatingDocument else { return nil }
        isCreatingDocument = true
        defer { isCreatingDocument = false }
        // A retry must not sit underneath the message its predecessor left behind: nothing
        // else clears this one, since the failure path never reaches load().
        clearError()
        // Work Offline is a strict no-network contract on every read path, so honour it here
        // too rather than POSTing behind the user's back and reporting a failure they asked
        // for. Creating locally is the whole point of the mode. A path that is known to be down
        // gets the same answer (`isOffline` covers both): the POST would hang until the
        // transport timeout and then take this very fallback, so skip straight to it.
        if availability.isOffline {
            return createLocalDocument()
        }
        let marker = diagnostics?.marker()
        do {
            let document = try await client.createDocument(title: "")
            // The new page opens now; the list catches up behind it rather than holding the
            // caller until the refetch answers.
            Task { await load() }
            return document
        } catch {
            // **Fall back only for a failure that is worth retrying.** Not, strictly, one that
            // "could not have created anything": a `.network` timeout can hide a POST the
            // server applied, and a 502/504 can sit in front of an origin that created the
            // document. The accepted residual is one orphaned *empty* document per such
            // response — the body is enqueued after migration, so the orphan never holds
            // content — which is the same trade the replay accepts for a lost response, and
            // the opposite of the `.decoding` case, where a 2xx makes creation likely enough
            // to block the retry outright.
            // `retryableSaveFailure` is the same classifier the save path uses: transport,
            // 5xx, rate limit. A rejection on the merits (a 400, a 403) means the server
            // answered and declined, and minting a local document there would promise a
            // replay that will be declined again — so those keep today's error.
            //
            // `.sessionExpired` is deliberately *not* a fallback either: the re-login sheet
            // is already up, and the document would be minted against an account the user is
            // in the middle of re-authenticating.
            // Online, so "go online" would be the wrong advice: with no saved server setup
            // the fallback keeps the create's own failure rather than minting a classic draft.
            if let apiError = error as? DocsAPIError, retryableSaveFailure(apiError),
                !saveCoordinator.localCreateNeedsServerSetup
            {
                return createLocalDocument()
            }
            errorKey = .home_error_create
            errorDetail = requestFailureDetail(after: marker, in: diagnostics)
            return nil
        }
    }

    // MARK: - Error state

    /// The one way an error leaves the screen without a reload. `createDocument`'s failure
    /// path never reaches `load()`, so before this the message could only be cleared by a
    /// pull-to-refresh — it looked permanent.
    func dismissError() {
        clearError()
    }

    private func clearError() {
        errorKey = nil
        errorDetail = nil
    }

    /// Drops only the list-load failure, leaving an unrelated action error (delete, pin,
    /// create) that arrived while a silent reload was in flight.
    private func clearLoadError() {
        guard errorKey == .home_error_load else { return }
        clearError()
    }

}
