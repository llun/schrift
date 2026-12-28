import Foundation

/// Choosing where a document should live.
///
/// The top level, then any page that can take a child, at any depth. Roots arrive paged, as
/// every other list here; a page's children arrive the first time it is opened and stay for the
/// life of the sheet. Search replaces that tree with a flat list until the text is cleared,
/// which shows the tree again exactly as it was opened.
///
/// A page is never offered inside itself: the moved document is left out of every level, so its
/// branch cannot be opened, and a search hit whose path begins with that document's is one of
/// its descendants and is dropped. The server still refuses a bad move with 400.
@MainActor
@Observable
final class MoveDocumentViewModel {
    /// Server documents at the top level, minus this one.
    private(set) var destinations: [Document] = []
    /// Top-level documents that exist only on this device. Offered **only** when the document
    /// being moved is itself local: `documents/{local-uuid}/move/` names nothing on the server,
    /// so a server document filed under one could never be sent.
    private(set) var localDestinations: [Document] = []
    private(set) var isLoading = false
    /// Whether a load has finished. Distinct from `!isLoading`, which is also true *before*
    /// the first one: the view renders before its `.task` runs, so without this the sheet
    /// shows its empty state for a frame on every open.
    private(set) var hasLoaded = false
    private(set) var isMoving = false
    var errorKey: L10nKey?
    /// The server's plain-text explanation when it refused a move (400 `target_document_id` or
    /// 403 `detail`); nil for any other failure or when the response carried no reason.
    var errorDetail: String?
    /// Set once the move has landed, so the view can dismiss and tell its presenter.
    private(set) var didMove = false
    /// The next page of roots past the first, which the sheet's end row loads
    /// (`loadMoreDestinations`): there are more documents than the picker's first page, and the
    /// roots among the later ones are just as valid a destination.
    private(set) var cursor = PageCursor()
    /// What the field holds. Empty shows the tree; anything else, the search.
    var query = ""
    /// Pages the last search found that can take this move. Empty while the tree is showing.
    private(set) var searchResults: [Document] = []
    /// True from the keystroke until that search lands, so the empty state waits for the answer.
    private(set) var isSearchLoading = false
    /// Parents with a children fetch in flight. The chevron draws a spinner from this.
    private(set) var loading: Set<UUID> = []

    private let documentID: UUID
    /// The document as the presenting surface is drawing it, when there is one. A row surface
    /// has it; the editor's Options sheet does not (it holds an id and a title), and nil there
    /// is honest — the destination picks the document up on its next fetch rather than caching
    /// a row with an invented `depth`/`path`.
    private let row: Document?
    private let actions: DocumentActions
    private let client: DocsAPIClient
    private let saveCoordinator: DocumentSaveCoordinator?
    private let signedInUser: SignedInUserStore
    private let userDefaults: UserDefaults
    private let availability: OnlineAvailability?
    private let diagnostics: APIDiagnosticsLog?
    /// Debounce for `search`, injected so a test can release it without waiting.
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    /// Work Offline, or no connection at all where the presenter knows of one.
    private var isOffline: Bool {
        availability?.isOffline ?? userDefaults.bool(forKey: "schrift.workOffline")
    }

    init(
        client: DocsAPIClient,
        documentID: UUID,
        row: Document? = nil,
        saveCoordinator: DocumentSaveCoordinator? = nil,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        userDefaults: UserDefaults = .standard,
        availability: OnlineAvailability? = nil,
        diagnostics: APIDiagnosticsLog? = nil,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.client = client
        self.documentID = documentID
        self.row = row
        self.saveCoordinator = saveCoordinator
        self.signedInUser = signedInUser
        self.userDefaults = userDefaults
        self.availability = availability
        self.diagnostics = diagnostics ?? saveCoordinator?.diagnostics
        self.sleep = sleep
        self.movedPath = row?.path
        self.actions = DocumentActions(
            client: client, saveCoordinator: saveCoordinator, signedInUser: signedInUser)
    }

    /// Whether this document exists **only** on the device — the ladder's own test, not
    /// `isPendingCreate` alone.
    ///
    /// The two differ for a *checkpointed* record, which is still `isPendingCreate` while a
    /// real server document exists under `syncedServerID`. Using the looser predicate here made
    /// the sheet describe such a document as local while the ladder moved it as a server one,
    /// so every row in the picker failed: "Home" sent no sibling root and the ladder refused
    /// it, and each local destination was refused as a client-minted parent.
    var isLocalDocument: Bool {
        actions.isLocalDocument(documentID) && saveCoordinator?.syncedServerID(forLocalID: documentID) == nil
    }

    /// Whether to offer the top level as a destination.
    ///
    /// For a local document the record's own `parentID` answers it exactly, and no target is
    /// needed — it is re-parented here.
    ///
    /// A **server** document is promoted by being filed *beside* an existing root, so the
    /// affordance is only real once there is a root to name: offering it with none fetched —
    /// Work Offline, a failed load, or a first page that happens to hold no roots — draws a row
    /// whose only possible outcome is the generic move error. So it is withheld until a load
    /// has produced one. Past that, the depth decides: a root is already there. When the depth
    /// is unknown (the Options sheet, which has an id rather than a row) the row is offered —
    /// a root filed beside another root is a harmless no-op, whereas withholding it would
    /// strand a sub-page opened straight from a link with no way back to the top level.
    var offersHome: Bool {
        if isLocalDocument { return saveCoordinator?.pendingCreateParentID(forLocalID: documentID) != nil }
        guard hasLoaded, siblingRootID != nil else { return false }
        guard let depth = resolvedDepth ?? row?.depth else { return true }
        return depth > 1
    }

    /// True once a load has finished and found nowhere to put the document. Gated on
    /// `errorKey` too: a failed load already says so, and drawing "no destinations" underneath
    /// it would state a second, contradictory reason — and on `cursor`, since a first page of
    /// nothing but sub-pages is not the end of the list.
    var isEmpty: Bool {
        hasLoaded && !isLoading && errorKey == nil && !offersHome && destinations.isEmpty
            && localDestinations.isEmpty && !cursor.hasMore
    }

    /// The sheet's end row: another page past the first, or nothing (`LoadMoreState`).
    var loadMoreState: LoadMoreState {
        cursor.state(isOffline: isOffline)
    }

    /// The depth learned from this load, over the row's: the row may be from before an earlier
    /// move, and some callers have none.
    private var resolvedDepth: Int?

    /// A root to file this document beside, which is what a move to Home is. Not one of
    /// `destinations`: being filed beside a page asks nothing of its `childrenCreate`.
    private var siblingRootID: UUID?

    /// Latest-wins, because this has **two** callers: the view's `.task` and the stale-local-
    /// destination refusal below. Without it a superseded load resumes after the newer one and
    /// overwrites its answer — including replacing a refusal's `move_error` with the older
    /// fetch's `move_error_load`, which explains the wrong failure. Deliberately not a `defer`,
    /// for the reason `HomeViewModel` states: a superseded load must not clear a newer load's
    /// spinner.
    private var loadGeneration = 0

    /// Children fetched for this sheet, keyed by parent. Kept across collapse and across a
    /// search, and dropped when the root list is loaded again.
    private var levels: [UUID: [Document]] = [:]
    private var expanded: Set<UUID> = []
    /// The moved document's materialised path, once something in this load has named it.
    private var movedPath: String?
    /// Which load the sheet's Try again repeats. A refused move is not one of these.
    private var loadFailures: Set<LoadFailure> = []
    private var searchGeneration = 0
    /// False until the search in flight, if any, has landed. The empty state waits on it.
    private var searchDidLand = false

    /// Parent id `treeRows` hangs the roots on. Not a document.
    private static let treeRoot = UUID(uuidString: "00000000-0000-4000-8000-000000000001")!

    private enum LoadFailure: Hashable {
        case destinations
        case level(UUID)
        case search
    }

    /// The open tree, roots at depth 0. Unchanged by a search.
    var treeRows: [PagesTreeRow] {
        var children = levels
        children[Self.treeRoot] = destinations
        return pagesTreeRows(parentID: Self.treeRoot, children: children, expanded: expanded)
    }

    /// A non-empty trimmed query: the sheet shows search hits instead of the tree.
    var isFiltering: Bool { !trimmedQuery.isEmpty }

    /// Local rows matching the query. The whole local list when the field is empty.
    var visibleLocalDestinations: [Document] {
        let trimmed = trimmedQuery
        guard !trimmed.isEmpty else { return localDestinations }
        return localDestinations.filter { titleMatches($0, query: trimmed) }
    }

    /// The search found nothing it can offer. Not true while the request is still out, and not
    /// under a load error, which already says why the list is blank.
    var isSearchEmpty: Bool {
        isFiltering && searchDidLand && !isSearchLoading && errorKey != .move_error_load
            && visibleLocalDestinations.isEmpty && searchResults.isEmpty
    }

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func loadDestinations() async {
        // The search's own failure stays: loading the tree again does not answer it.
        loadFailures.formIntersection([.search])
        errorKey = loadFailures.isEmpty ? nil : .move_error_load
        errorDetail = nil
        resolvedDepth = nil
        isLoading = true
        loadGeneration += 1
        let generation = loadGeneration

        // A local document can be filed under another local one — the replay orders the two
        // creates — so those are worth offering even with no network at all.
        localDestinations =
            isLocalDocument
            ? (saveCoordinator?.pendingLocalDocuments(parentID: nil, currentUserID: signedInUser.userID) ?? [])
                .filter { $0.id != documentID }
            : []

        // Offline is a no-network contract on every read path — the same early return
        // `HomeViewModel`, `SharedViewModel` and `PagesTreeViewModel` make. Local destinations
        // are already in hand and stay offered.
        guard !isOffline else {
            if !isLocalDocument { errorKey = .move_offline_explanation }
            isLoading = false
            hasLoaded = true
            return
        }

        var hasMore: Bool?
        do {
            let response = try await client.listDocuments()
            guard generation == loadGeneration else { return }
            noteMovedDocument(in: response.results)
            siblingRootID = otherRoots(in: response.results).first?.id
            destinations = offeredDestinations(from: response.results)
            // A new root list: an open branch belonged to the list it replaced.
            levels = [:]
            expanded = []
            hasMore = response.next != nil
        } catch {
            guard generation == loadGeneration else { return }
            // Silent when there is still something to choose from — the cached-data silence
            // rule every list here follows. Loud only when the sheet would otherwise be blank.
            if localDestinations.isEmpty, !offersHome { noteLoadFailure(.destinations) }
        }
        guard generation == loadGeneration else { return }
        await resolveMovedDocument(generation: generation)
        guard generation == loadGeneration else { return }
        isLoading = false
        hasLoaded = true
        // Last: the end row asks once as it becomes ready, and a load in flight turns it away.
        if let hasMore { cursor.reset(hasMore: hasMore) }
    }

    /// The next page of destinations, when the sheet's end row scrolls into view or its Try
    /// again is tapped. Nothing offline (Work Offline included), past the last page, or while a
    /// load or a move is in flight; a page that lands after the list started again from its
    /// first page is dropped, and a failure marks the end row rather than the sheet's error.
    func loadMoreDestinations() async {
        guard !isLoading, !isMoving, !isOffline,
            let cursorGeneration = cursor.begin()
        else { return }
        let page = cursor.nextPage
        let generation = loadGeneration
        let response: PaginatedResponse<Document>
        do {
            response = try await client.listDocuments(page: page)
        } catch {
            cursor.fail(generation: cursorGeneration)
            return
        }
        // The list started again (another load) while this page was in flight.
        guard generation == loadGeneration,
            cursor.land(generation: cursorGeneration, hasMore: response.next != nil)
        else { return }
        noteMovedDocument(in: response.results)
        siblingRootID = siblingRootID ?? otherRoots(in: response.results).first?.id
        destinations = appendingPage(offeredDestinations(from: response.results), to: destinations)
    }

    /// Opens or closes one page. The first open fetches its children; later opens reuse them.
    /// A failure closes it again and says so, without touching the rest of the tree.
    func toggle(_ document: Document) async {
        if expanded.contains(document.id) {
            expanded.remove(document.id)
            return
        }
        if levels[document.id] != nil {
            expanded.insert(document.id)
            return
        }
        await loadChildren(of: document.id)
    }

    /// The sheet's Try again. A refused move is retried by picking another row, not here.
    func retryFailedLoad() async {
        let failures = loadFailures
        if failures.isEmpty || failures.contains(.destinations) { await loadDestinations() }
        for case .level(let parentID) in failures where !failures.contains(.destinations) {
            await loadChildren(of: parentID)
        }
        if failures.contains(.search) { await search() }
    }

    /// Search hits, after a short pause, newest query wins. Offline filters the local rows and
    /// asks for nothing. Clearing the field leaves the tree as it was opened.
    func search() async {
        searchGeneration += 1
        let generation = searchGeneration
        let trimmed = trimmedQuery
        guard !trimmed.isEmpty else {
            searchResults = []
            searchDidLand = false
            isSearchLoading = false
            clearLoadError(.search)
            return
        }
        guard !isOffline else {
            searchResults = []
            searchDidLand = true
            isSearchLoading = false
            return
        }
        clearLoadError(.search)
        isSearchLoading = true
        searchDidLand = false
        defer { if generation == searchGeneration { isSearchLoading = false } }
        do {
            try await sleep(.milliseconds(300))
        } catch {
            return
        }
        guard generation == searchGeneration, !Task.isCancelled, trimmedQuery == trimmed else { return }
        do {
            // shortcut: first page only, add a cursor when a query fills a page.
            let response = try await client.searchDocuments(query: trimmed)
            guard generation == searchGeneration, !Task.isCancelled, trimmedQuery == trimmed else { return }
            searchResults = response.results.filter(canChoose)
            searchDidLand = true
        } catch {
            guard generation == searchGeneration, !Task.isCancelled, trimmedQuery == trimmed else { return }
            searchResults = []
            searchDidLand = true
            noteLoadFailure(.search)
        }
    }

    /// Whether the move can land here. A local row always can: its `childrenCreate` is false
    /// only because the server has never seen the id.
    func canChoose(_ document: Document) -> Bool {
        if localDestinations.contains(where: { $0.id == document.id }) { return true }
        if isInMovedSubtree(document) || isPendingDelete(document) { return false }
        return !document.abilities.statesChildrenCreate || document.abilities.childrenCreate
    }

    /// Roots this page of the list offers. A page the server says cannot take a child stays
    /// when it has children of its own, so the row can still be opened; `canChoose` is what
    /// refuses the move. Silence on `childrenCreate` is not a refusal — it decodes to false too.
    private func offeredDestinations(from results: [Document]) -> [Document] {
        otherRoots(in: results).filter(showsInTree)
    }

    private func otherRoots(in results: [Document]) -> [Document] {
        results.filter { candidate in
            candidate.depth == 1 && !isInMovedSubtree(candidate) && !isPendingDelete(candidate)
        }
    }

    /// Kept in the tree: choosable, or not choosable but still a branch worth opening. Never
    /// this document, a descendant, or a page on its way to being deleted.
    private func showsInTree(_ document: Document) -> Bool {
        if isInMovedSubtree(document) || isPendingDelete(document) { return false }
        return canChoose(document) || document.numchild > 0
    }

    /// This page, or a descendant of it. A descendant's path is this path plus further segments,
    /// so an equal path is not one — two roots can share a path string only in a fixture.
    private func isInMovedSubtree(_ document: Document) -> Bool {
        if document.id == documentID { return true }
        guard let path = knownMovedPath else { return false }
        return document.path.count > path.count && document.path.hasPrefix(path)
    }

    private var knownMovedPath: String? {
        guard let movedPath, !movedPath.isEmpty else { return nil }
        return movedPath
    }

    private func isPendingDelete(_ document: Document) -> Bool {
        saveCoordinator?.isListablePendingDelete(
            documentID: document.id, currentUserID: signedInUser.userID) ?? false
    }

    private func noteMovedDocument(in results: [Document]) {
        guard let mine = results.first(where: { $0.id == documentID }) else { return }
        resolvedDepth = mine.depth
        movedPath = mine.path
    }

    /// Not in the list: one read for the path and the depth, since a row can predate an earlier
    /// move. A failure keeps the row's — the server still refuses a move into the subtree.
    private func resolveMovedDocument(generation: Int) async {
        guard !isLocalDocument, resolvedDepth == nil else { return }
        let fetched: Document
        do {
            fetched = try await client.document(documentID: documentID)
        } catch {
            return
        }
        guard generation == loadGeneration else { return }
        movedPath = fetched.path
        resolvedDepth = fetched.depth
        searchResults = searchResults.filter(canChoose)
    }

    private func loadChildren(of parentID: UUID) async {
        guard !isOffline, !loading.contains(parentID) else { return }
        loading.insert(parentID)
        let generation = loadGeneration
        defer { loading.remove(parentID) }
        do {
            let children = try await client.listChildren(documentID: parentID)
            guard generation == loadGeneration else { return }
            levels[parentID] = children.filter(showsInTree)
            expanded.insert(parentID)
            clearLoadError(.level(parentID))
        } catch {
            guard generation == loadGeneration else { return }
            expanded.remove(parentID)
            noteLoadFailure(.level(parentID))
        }
    }

    private func noteLoadFailure(_ failure: LoadFailure) {
        errorKey = .move_error_load
        loadFailures.insert(failure)
    }

    /// Drops the load error once no load is still failed. A refused move stays.
    private func clearLoadError(_ failure: LoadFailure) {
        guard loadFailures.remove(failure) != nil else { return }
        if loadFailures.isEmpty, errorKey == .move_error_load { errorKey = nil }
    }

    private func titleMatches(_ document: Document, query: String) -> Bool {
        document.title?.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }

    func moveToHome() async {
        // A **local** document is re-parented here and needs no target, so nil is the right
        // answer for one. A server document is promoted by being filed beside an existing
        // root: `offersHome` withholds the affordance when there is none to name, and the
        // ladder refuses a nil target for a server document with the same `move_error` — so
        // there is deliberately no third check here saying the same thing a third time.
        await perform(.root(siblingRootID: isLocalDocument ? nil : siblingRootID))
    }

    func move(under parent: Document) async {
        // **A local destination is re-checked at tap time, because the list is a snapshot.**
        // While this sheet is up, a sync pass can POST the destination, migrate it, and
        // `removePendingCreate` its record — after which its `localID` names nothing anywhere.
        // `moveLocalDocument` cannot catch that: a dead local id is indistinguishable from a
        // server id to everything below this line, so its cycle walk simply terminates and the
        // move is accepted. The document is then filed under an id that does not exist, the
        // replay POSTs `documents/{dead-uuid}/children/`, takes a 404, probes, takes another,
        // and **silently re-roots** it — the outcome the whole create-ordering machinery exists
        // to make unreachable, reported to the user as a successful move. Only this layer knows
        // the row came from `localDestinations`, so only this layer can refuse it.
        if localDestinations.contains(where: { $0.id == parent.id }),
            saveCoordinator?.isPendingCreate(documentID: parent.id) != true
        {
            guard !isMoving else { return }
            // Busy for its own duration, exactly as `perform` is: this awaits a fetch, and
            // without it the rows stay live and a second tap could land a real move whose
            // `didMove` this branch would then report as its own.
            isMoving = true
            didMove = false
            // Refresh first — `loadDestinations` clears `errorKey` on entry — so the sheet ends
            // up showing the destinations that still exist, with the failure explained.
            await loadDestinations()
            isMoving = false
            errorKey = .move_error
            errorDetail = nil
            return
        }
        await perform(.under(parentID: parent.id))
    }

    private func perform(_ destination: DocumentMoveDestination) async {
        guard !isMoving else { return }
        errorKey = nil
        errorDetail = nil
        // Reset alongside the error: the view reads `didMove` as "*this* attempt landed", and
        // this model outlives its sheet on the Options route (that screen owns it in its own
        // `@State`), so a stale true would let a later failed attempt report success.
        didMove = false
        isMoving = true
        defer { isMoving = false }
        let marker = diagnostics?.marker()
        switch await actions.move(documentID: documentID, row: row, to: destination) {
        case .moved:
            didMove = true
        case .failed:
            errorKey = .move_error
            errorDetail = requestFailureReason(after: marker, in: diagnostics) {
                $0.method == "POST" && $0.path.hasSuffix("/move/") && ($0.statusCode == 400 || $0.statusCode == 403)
            }
        }
    }
}
