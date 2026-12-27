import Foundation

/// How many accesses answers are written to `enrichment` at once. Every write re-renders the list,
/// so one per document rewraps the titles row by row; a few rows of lag is the price of one update.
let sharedEnrichmentBatchSize = 4

@MainActor
@Observable
final class SharedViewModel {
    /// Documents shared with the current user (newest first).
    private var rawDocuments: [Document] = []
    private var pinRevision = -1
    var documents: [Document] {
        get {
            saveCoordinator?.pins.applyingFlags(rawDocuments, ownerUserID: signedInUser.userID, fetchedAt: pinRevision)
                ?? rawDocuments
        }
        set { rawDocuments = newValue }
    }
    /// Best-effort per-document members + creator name, resolved from each
    /// document's accesses after the list lands. Absent ⇒ date-only subtitle,
    /// no avatars.
    var enrichment: [UUID: SharedRowEnrichment] = [:]
    /// The server's total, from the last page it answered (or the cache offline). The list
    /// pages, so it can hold fewer rows than this; nil when no total is known.
    private(set) var totalCount: Int?
    /// What the header counts: the server's total, or the rows loaded when no total is known.
    var documentCount: Int { totalCount ?? rawDocuments.count }
    /// The next page past the rows loaded (`loadMore`).
    private(set) var cursor = PageCursor()
    /// The end row: nothing offline, past the last page, or for rows not fetched for the
    /// signed-in account (the only list a next page may be appended to).
    var loadMoreState: LoadMoreState {
        rowsSession.ownsList(now: signedInUser.session) ? cursor.state(isOffline: isOffline) : .hidden
    }
    /// The sign-in the rows were fetched (or read from the cache) under: the account, nil when it
    /// was unknown, and the identity epoch. While they are still the signed-in account's
    /// (`SignedInSession.ownsList`; see `HomeViewModel.recentRows`) a next page joins them and the
    /// automatic re-check fetches every loaded page again; otherwise it starts again from page 1.
    /// The epoch -1 matches no sign-in.
    private var rowsSession = SignedInSession(userID: nil, epoch: -1)
    /// A list load is in flight. Whether that shows as a placeholder is decided
    /// by `showsLoadingPlaceholder`.
    var isLoading = false
    var errorKey: L10nKey?
    /// Offline whenever the path is down or Work Offline is on (live, from `availability`), or
    /// the last fetch failed with a transport (`DocsAPIError.network`) failure. The failure flag is
    /// latched until a load succeeds or the cache is served on purpose.
    var isOffline: Bool { availability.isOffline || loadFailedOffline }
    /// Transport evidence only (no Work Offline preference), for the debounced banner.
    var offlineStatusEvidence: Bool { availability.transportOfflineEvidence || loadFailedOffline }
    private var loadFailedOffline = false

    let client: DocsAPIClient
    /// The one shared connectivity + Work Offline signal (the Home view model's instance in the
    /// app). Offline means cache only, no request, no error; its token discards a response that
    /// crossed an offline/reconnect flip.
    let availability: OnlineAvailability
    let cache: DocumentCacheStore
    /// Optional: nil simply means "no queued deletions to annotate here", which is what every
    /// existing call site and `#Preview` gets.
    let saveCoordinator: DocumentSaveCoordinator?
    let signedInUser: SignedInUserStore
    /// Monotonic guard: a completing fetch (list or enrichment) applies its
    /// outcome only if no newer load() superseded it (.task refires on every
    /// tab revisit and races .refreshable).
    private var loadGeneration = 0
    /// When the last successful list fetch landed, for `loadIfStale()`.
    @ObservationIgnored private var freshness = LoadFreshness<LoadKey>()
    /// The sign-in generation the last `loadIfStale` was asked under; a success recorded by any
    /// load is keyed on it, so a re-login never reads the previous account's list as fresh.
    @ObservationIgnored private var sessionGeneration = 0
    /// The account the last successful fetch was stamped for. A fetch that ran before the signed-in
    /// id was known cached its rows unstamped, so the editor's `[[` picker offered none of them;
    /// once the id arrives that fetch is no longer "fresh" for this account, whatever its age.
    @ObservationIgnored private var lastFetchedOwner: UUID?

    /// What a recorded success is valid for: the availability token and the session.
    struct LoadKey: Equatable {
        let token: OnlineAvailability.Token
        let sessionGeneration: Int
    }
    @ObservationIgnored private let now: () -> Date
    /// Documents whose deletion landed while a fetch was in flight. That fetch was issued
    /// before the DELETE and still names them, so its results are filtered through this before
    /// being applied or cached — invariant 0b, without cancelling the fetch (which would throw
    /// away every *other* row it carries, and on Home would discard a load fired from inside
    /// the sync pass that announced the deletion).
    ///
    /// **Never cleared.** A screen can have more than one fetch in flight, so clearing when one
    /// lands strips the others' protection mid-flight. A stale entry is inert rather than
    /// merely harmless: server ids are never reused — the revive mints a *new* local id — so an
    /// id that named a deleted document can never name a live one. It grows by one `UUID` per
    /// landed deletion per process.
    private var deletedSinceLoad: Set<UUID> = []
    /// The deletions above of rows this list was showing (the ones that lowered `totalCount`).
    private var deletedListedRows: Set<UUID> = []

    /// The server's `count` for a request issued when `deletedSinceLoad` was `deletedAtIssue`,
    /// minus this list's rows deleted here since: the server counted them before their DELETE
    /// landed, and `dropDeletedDocument` already took them off the total it replaces. A row counts
    /// as this list's if it was showing when deleted or the response carries it (`rows`).
    private func serverTotal(_ count: Int, deletedAtIssue: Set<UUID>, rows: [Document]) -> Int {
        let carried = Set(rows.map(\.id))
        let since = deletedSinceLoad.subtracting(deletedAtIssue).filter {
            deletedListedRows.contains($0) || carried.contains($0)
        }
        return max(count - since.count, 0)
    }
    /// True once a real local list exists (cached or fetched). An unknown list
    /// must never render as "0 documents"; nil ≠ empty.
    private var hasLoaded = false

    init(
        client: DocsAPIClient,
        cache: DocumentCacheStore? = nil,
        userDefaults: UserDefaults = .standard,
        saveCoordinator: DocumentSaveCoordinator? = nil,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        availability: OnlineAvailability? = nil,
        now: @escaping () -> Date = { Date() }
    ) {
        self.now = now
        self.client = client
        self.cache = cache ?? DocumentCacheStore(serverOrigin: client.serverOrigin)
        self.availability = availability ?? OnlineAvailability(userDefaults: userDefaults)
        self.saveCoordinator = saveCoordinator
        self.signedInUser = signedInUser
        // A landed deletion: drop the row from the array this view model holds. The caches are
        // purged by the coordinator, but these are its own — and leaving the row does worse
        // than linger, since the tombstone is gone and it would **un-strike** back into
        // looking like a live document.
        saveCoordinator?.observeDocumentDeleted(
            self,
            restored: { [weak self] in
                self?.deletedSinceLoad.remove($0)
                self?.deletedListedRows.remove($0)
            }
        ) { [weak self] documentID in
            self?.dropDeletedDocument(documentID)
        }
        // A save landed that this list cannot see for itself — a replayed push, a rename that
        // reached the server after the list was fetched, a page closed before its save did — so
        // the rows are stale. Re-read them straight away when they are on screen (the Mac
        // sidebar keeps this list beside the editor); otherwise the mark alone is enough, since
        // the next appearance fetches regardless of the freshness window.
        saveCoordinator?.observeListsOutdatedByLandedSave(self) { [weak self] in
            guard let self else { return }
            self.markListStale()
            guard self.isOnScreen else { return }
            // One reload for a burst of replayed saves, as Home does.
            self.landedSaveReload?.cancel()
            self.landedSaveReload = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                await self?.load()
            }
        }

        if let withMe = self.cache.loadSharedWithMeDocuments() {
            // Not `reseededSession(for:)`, which reads observed state: this initializer runs in a
            // view's body (`MainTabView`). See `HomeViewModel.init`.
            rowsSession =
                self.cache.sharedWithMeDocumentsOwner().map {
                    SignedInSession(userID: $0, epoch: signedInUser.epoch)
                } ?? SignedInSession(userID: nil, epoch: -1)
            rawDocuments = withMe
            totalCount = self.cache.loadSharedWithMeTotalCount()
            hasLoaded = true
        }
    }

    /// Set by the screen: a landed save reloads only a list somebody is looking at.
    @ObservationIgnored var isOnScreen = false
    @ObservationIgnored private var landedSaveReload: Task<Void, Never>?

    /// The sign-in rows re-seeded from the cache belong to: a stamped cache keeps its account; an
    /// unstamped one owns nothing (epoch -1), unless it is the very rows already on screen, which
    /// keep the session they were loaded under. See `HomeViewModel.reseededSession(for:)`.
    private func reseededSession(for cachedRows: [Document]) -> SignedInSession {
        if let owner = cache.sharedWithMeDocumentsOwner() {
            return SignedInSession(userID: owner, epoch: signedInUser.epoch)
        }
        if rowsSession.userID == nil, cachedRows.map(\.id) == rawDocuments.map(\.id) { return rowsSession }
        return SignedInSession(userID: nil, epoch: -1)
    }

    private func dropDeletedDocument(_ documentID: UUID) {
        if rawDocuments.contains(where: { $0.id == documentID }) {
            deletedListedRows.insert(documentID)
            if let totalCount { self.totalCount = max(totalCount - 1, 0) }
        }
        rawDocuments.removeAll { $0.id == documentID }
        enrichment[documentID] = nil
        // A fetch already in flight was issued before the DELETE and would write the row back,
        // into the cache as well (invariant 0b). Filtered rather than cancelled by a generation
        // bump — see `HomeViewModel`'s note: the announcement can fire from inside the very
        // load it would be discarding.
        deletedSinceLoad.insert(documentID)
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
        saveCoordinator?.isListablePendingDelete(
            documentID: document.id, currentUserID: signedInUser.userID) ?? false
    }

    /// Cancel a queued deletion, and kick the sync funnel: a draft this document had was
    /// suppressed while the tombstone stood, and undoing is exactly when it becomes replayable
    /// again.
    func undoPendingDelete(_ document: Document) {
        guard let saveCoordinator else { return }
        saveCoordinator.cancelPendingDelete(documentID: document.id)
        Task { await saveCoordinator.syncPendingDrafts() }
    }

    /// The shared delete/pin ladder, the same one Home's rows and the Options sheet go through.
    private var actions: DocumentActions {
        DocumentActions(client: client, saveCoordinator: saveCoordinator, signedInUser: signedInUser)
    }

    /// Whether this row is a document created on this device — a shared list only ever holds one
    /// as a checkpointed record, but the row's verbs ask before its abilities.
    func isLocalDocument(_ document: Document) -> Bool {
        actions.isLocalDocument(document.id)
    }

    /// Whether deleting this row also throws away sub-pages that exist nowhere else, so the
    /// confirmation can say so.
    func hasLocalSubpages(_ document: Document) -> Bool {
        actions.hasLocalSubpages(document.id)
    }

    /// Delete from a row. Like Home's, nothing is removed here: a landed deletion arrives through
    /// `observeDocumentDeleted`, and a queued one strikes the row through via `isDeletePending`.
    func deleteDocument(_ document: Document) async {
        switch await actions.delete(documentID: document.id) {
        case .deleted, .queued:
            break
        case .failed:
            errorKey = .options_error_delete
        }
    }

    /// Pin or unpin from a row. The pin store renders the answer on every list, so nothing here
    /// keeps a copy of its own.
    func toggleFavorite(_ document: Document) async {
        switch await actions.setFavorite(
            documentID: document.id, isFavorite: !document.isFavorite, row: document,
            isOffline: availability.isOffline)
        {
        case .queued, .changed:
            break
        case .failed:
            errorKey = .options_error_toggle_favorite
        }
    }

    /// Spinner only while fetching a list that has no local copy yet. A cached
    /// (even empty) list revalidates silently.
    var showsLoadingPlaceholder: Bool {
        isLoading && !hasLoaded && rawDocuments.isEmpty
    }

    /// The list (and "N documents" header) may render once known; a
    /// never-fetched/never-cached list shows neither — the banner/error conveys
    /// state instead of a false "0 documents".
    var showsDocumentList: Bool {
        hasLoaded || !rawDocuments.isEmpty
    }

    /// "Nothing shared with you yet" in place of a "0 documents" header: only for a known, empty
    /// list with no load error (the error text already explains an empty failed list).
    var showsEmptyState: Bool {
        showsDocumentList && rawDocuments.isEmpty && errorKey == nil
    }

    /// The next passive check fetches even inside the window: the Mac sidebar keeps this list on
    /// screen beside the editor, so it is re-read when the open document changes or is deleted.
    func markListStale() {
        freshness.invalidate()
    }

    /// The passive on-appear entry: skips the fetch when the last successful one is recent and
    /// the availability token is unchanged. Pull-to-refresh and other callers use `load()`.
    func loadIfStale(sessionGeneration: Int) async {
        self.sessionGeneration = sessionGeneration
        let key = LoadKey(token: availability.token, sessionGeneration: sessionGeneration)
        if freshness.isFresh(token: key, at: now()), lastFetchedOwner == signedInUser.userID { return }
        await load()
    }

    func load(userInitiated: Bool = false) async {
        // A visible error survives a silent reload (clearing it blinked a persistent failure
        // away and back); it leaves on success, offline, or a new error. Pull-to-refresh
        // starts clean.
        if userInitiated { errorKey = nil }
        loadGeneration += 1
        let generation = loadGeneration
        let fetchedPinRevision = saveCoordinator?.pins.revision ?? -1
        let loadSession = signedInUser.session
        let pinOwner = loadSession.userID

        // Offline (path down, or "Work offline" in Profile > Preferences): serve cache, never
        // hit the network, and say nothing — the banner reads `availability` live.
        if availability.isOffline {
            if let withMe = cache.loadSharedWithMeDocuments() {
                pinRevision = -1
                rowsSession = reseededSession(for: withMe)
                rawDocuments = withMe
                totalCount = cache.loadSharedWithMeTotalCount()
                hasLoaded = true
            }
            loadFailedOffline = false
            errorKey = nil
            isLoading = false
            return
        }

        let availabilityToken = availability.token
        let hadCache = hasLoaded
        isLoading = true
        let deletedAtIssue = deletedSinceLoad
        let firstPage: PaginatedResponse<Document>
        do {
            firstPage = try await client.listDocuments(isCreatorMe: false, ordering: "-updated_at")
        } catch {
            guard generation == loadGeneration else { return }
            // A cancelled load learned nothing: not offline, not an error (see Home's `load`).
            if Task.isCancelled {
                isLoading = false
                return
            }
            guard availability.permitsResponse(for: availabilityToken) else {
                isLoading = false
                return
            }
            // A real 401 is not "offline": the client's onSessionExpired hook has
            // already raised the app-level re-login sheet, so keep cache silently.
            let failed = (error as? DocsAPIError) != .sessionExpired
            // Only a transport failure can explain Offline; HTTP errors (403/429/5xx) must not.
            if case .network = error as? DocsAPIError {
                loadFailedOffline = true
            } else {
                loadFailedOffline = false
            }
            // Loud when a failing load has no cache to fall back on, or on an
            // explicit pull-to-refresh.
            if failed, userInitiated || !hadCache {
                errorKey = .shared_error_load
            }
            isLoading = false
            return
        }
        guard generation == loadGeneration else { return }
        guard availability.permitsResponse(for: availabilityToken) else {
            isLoading = false
            return
        }
        // The automatic re-check fetches again every page loaded, in order, so the rows beyond
        // the first 20 stay and are current. A pull to refresh, or rows that are not this
        // sign-in's, start again from page 1. It claims the cursor first, so a next page in
        // flight is dropped rather than joining rows about to be replaced.
        let isReCheck = !userInitiated && rowsSession.ownsList(now: loadSession)
        let pages = isReCheck ? cursor.pagesToRefetch(holding: rawDocuments.count) : 1
        let reCheckGeneration = isReCheck ? cursor.beginRefetch() : nil
        // Every exit that does not `restart` the cursor gives it back as it was, so a superseded
        // re-check cannot leave the end row stuck on placeholders.
        defer { if let reCheckGeneration { cursor.endRefetch(generation: reCheckGeneration) } }
        let fetched = await fetchFollowingPages(
            after: firstPage, through: pages,
            isCurrent: { generation == loadGeneration && loadSession.ownsList(now: signedInUser.session) }
        ) { page in
            try await client.listDocuments(isCreatorMe: false, ordering: "-updated_at", page: page)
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
        let rows = refetch.rows.filter { !deletedSinceLoad.contains($0.id) }
        cursor.restart(afterPages: refetch.pages, hasMore: refetch.hasMore)
        pinRevision = fetchedPinRevision
        if rawDocuments != rows { rawDocuments = rows }
        totalCount = serverTotal(firstPage.count, deletedAtIssue: deletedAtIssue, rows: refetch.rows)
        rowsSession = loadSession
        saveCoordinator?.pins.didReadFlags(rows, ownerUserID: pinOwner, fetchedAt: fetchedPinRevision)
        saveToCache(rows, owner: pinOwner, pinRevision: fetchedPinRevision)
        hasLoaded = true
        loadFailedOffline = false
        errorKey = nil
        isLoading = false
        lastFetchedOwner = pinOwner
        freshness.noteSuccess(
            token: LoadKey(token: availabilityToken, sessionGeneration: sessionGeneration), at: now())
        // Prune enrichment to the current list: a document that is no longer
        // shared can't keep showing stale avatars, and the dictionary can't grow
        // without bound across a long session. Surviving entries are overwritten
        // as fresh accesses land.
        let currentIDs = Set(rows.map(\.id))
        enrichment = enrichment.filter { currentIDs.contains($0.key) }

        // Enrichment runs *outside* the list-load do/catch above and never
        // throws — so a decorative accesses failure can never be caught there
        // and misreported as a failed document list (offline / errorKey). One `/accesses/` GET per
        // row, so the first page and the rows with none yet: a re-check of many pages keeps
        // what the rows past the first already have rather than asking again for every row.
        let firstPageIDs = Set(firstPage.results.map(\.id))
        await enrich(
            documents: rows.filter { firstPageIDs.contains($0.id) || enrichment[$0.id] == nil },
            generation: generation, availabilityToken: availabilityToken)
    }

    /// Every page loaded is cached, so offline shows all of them, with the server's total.
    private func saveToCache(_ rows: [Document], owner: UUID?, pinRevision: Int) {
        cache.saveSharedWithMeDocuments(
            saveCoordinator?.pins.applyingFlags(
                rows, ownerUserID: signedInUser.userID, fetchedAt: pinRevision, includePending: false) ?? rows,
            totalCount: totalCount,
            // The account this load ran under: what lets the editor's `[[` picker offer these
            // rows to that account only.
            fetchedFor: owner)
    }

    /// The next page, when the end row scrolls into view or Try again is tapped. Nothing offline,
    /// past the last page, while one is in flight, or unless the rows are still the signed-in
    /// account's (`SignedInSession.ownsList`; checked again on landing, with the rows unchanged). A failure keeps the rows and marks the end
    /// row (`loadMoreState`), never `errorKey`; a page that lands after the list started again
    /// (pull to refresh, another account) is dropped.
    func loadMore() async {
        let claimed = rowsSession
        let owner = claimed.userID
        guard !isOffline, claimed.ownsList(now: signedInUser.session), let cursorGeneration = cursor.begin()
        else { return }
        let page = cursor.nextPage
        let fetchedPinRevision = saveCoordinator?.pins.revision ?? -1
        let availabilityToken = availability.token
        let deletedAtIssue = deletedSinceLoad
        let response: PaginatedResponse<Document>
        do {
            response = try await client.listDocuments(isCreatorMe: false, ordering: "-updated_at", page: page)
        } catch {
            cursor.fail(generation: cursorGeneration)
            return
        }
        // The account, or the rows' sign-in, changed while it was in flight.
        guard availability.permitsResponse(for: availabilityToken), rowsSession == claimed,
            claimed.ownsList(now: signedInUser.session)
        else {
            cursor.abandon(generation: cursorGeneration)
            return
        }
        guard cursor.land(generation: cursorGeneration, hasMore: response.next != nil) else { return }
        let added = response.results.filter { !deletedSinceLoad.contains($0.id) }
        let rows = appendingPage(added, to: rawDocuments)
        let newRows = Array(rows.dropFirst(rawDocuments.count))
        rawDocuments = rows
        totalCount = serverTotal(response.count, deletedAtIssue: deletedAtIssue, rows: response.results)
        saveCoordinator?.pins.didReadFlags(added, ownerUserID: owner, fetchedAt: fetchedPinRevision)
        saveToCache(rows, owner: owner, pinRevision: pinRevision)
        // Dropped only by a load that starts from here on; one that landed during the request
        // kept these rows (or the cursor generation would have dropped them above).
        await enrich(documents: newRows, generation: loadGeneration, availabilityToken: availabilityToken)
    }

    /// Fetch each document's accesses concurrently and resolve avatars +
    /// creator name. Best-effort: a per-document failure leaves that row
    /// un-enriched and never surfaces an error or "offline". Generation-guarded
    /// so a superseded load's late results are dropped.
    ///
    /// The answers are written back in batches: each write to `enrichment` re-renders the list, and
    /// one per document rewraps the titles one by one. A slow request holds back at most the last
    /// batch.
    private func enrich(documents: [Document], generation: Int, availabilityToken: OnlineAvailability.Token) async {
        guard availability.permitsResponse(for: availabilityToken) else { return }
        await withTaskGroup(of: (UUID, SharedRowEnrichment?).self) { group in
            for document in documents {
                let id = document.id
                let creator = document.creator
                group.addTask { [client] in
                    do {
                        let accesses = try await client.listAccesses(documentID: id)
                        return (
                            id,
                            SharedRowEnrichment(
                                sharedByName: sharedCreatorName(accesses: accesses, creator: creator),
                                memberNames: sharedMemberNames(accesses: accesses)
                            )
                        )
                    } catch {
                        return (id, nil)
                    }
                }
            }
            var batch: [UUID: SharedRowEnrichment] = [:]
            for await (id, result) in group {
                guard generation == loadGeneration, availability.permitsResponse(for: availabilityToken) else {
                    continue
                }
                if let result { batch[id] = result }
                guard batch.count >= sharedEnrichmentBatchSize else { continue }
                applyEnrichment(batch)
                batch.removeAll()
            }
            guard generation == loadGeneration, availability.permitsResponse(for: availabilityToken) else { return }
            applyEnrichment(batch)
        }
    }

    /// One list update for a batch of answers, skipping any document deleted since they were
    /// gathered: its entry was nil'd by the observer, and writing a result back would revive it.
    private func applyEnrichment(_ results: [UUID: SharedRowEnrichment]) {
        for (id, result) in results where !deletedSinceLoad.contains(id) { enrichment[id] = result }
    }

    /// Explicit pull-to-refresh: surfaces failures instead of swallowing them
    /// behind cached rows.
    func refresh() async {
        await load(userInitiated: true)
    }
}
