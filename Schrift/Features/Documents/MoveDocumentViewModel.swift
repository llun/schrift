import Foundation

/// Choosing where a document should live.
///
/// The destinations offered are **top-level documents only**, plus "Home" when the document is
/// not already there. That is a deliberate v1 shape rather than a limitation of the endpoint:
/// a one-level list needs no expand/collapse state, and it makes the one
/// genuinely dangerous move — filing a document inside its own subtree — nearly unreachable,
/// since a root can only be a descendant of another root in the rare case the server settles
/// with a 400 anyway. The list is paged like every other: the roots among the pages past the
/// first are destinations too.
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
    /// The next page of destinations past the first, which the sheet's end row loads
    /// (`loadMoreDestinations`): there are more documents than the picker's first page, and the
    /// roots among the later ones are just as valid a destination.
    private(set) var cursor = PageCursor()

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
        diagnostics: APIDiagnosticsLog? = nil
    ) {
        self.client = client
        self.documentID = documentID
        self.row = row
        self.saveCoordinator = saveCoordinator
        self.signedInUser = signedInUser
        self.userDefaults = userDefaults
        self.availability = availability
        self.diagnostics = diagnostics ?? saveCoordinator?.diagnostics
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
        guard let depth = row?.depth ?? resolvedDepth else { return true }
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

    /// The depth learned from the destinations fetch, for a caller that had no row to read it
    /// from: a document listed among the roots is a root.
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

    func loadDestinations() async {
        errorKey = nil
        errorDetail = nil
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

        do {
            let response = try await client.listDocuments()
            guard generation == loadGeneration else { return }
            if let mine = response.results.first(where: { $0.id == documentID }) {
                resolvedDepth = mine.depth
            }
            siblingRootID = otherRoots(in: response.results).first?.id
            destinations = offeredDestinations(from: response.results)
            cursor.reset(hasMore: response.next != nil)
        } catch {
            guard generation == loadGeneration else { return }
            // Silent when there is still something to choose from — the cached-data silence
            // rule every list here follows. Loud only when the sheet would otherwise be blank.
            if localDestinations.isEmpty, !offersHome { errorKey = .move_error_load }
        }
        isLoading = false
        hasLoaded = true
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
        siblingRootID = siblingRootID ?? otherRoots(in: response.results).first?.id
        destinations = appendingPage(offeredDestinations(from: response.results), to: destinations)
    }

    /// What a page offers as a destination: roots only, since the picker offers one level, minus
    /// this document, anything on its way to being deleted, and any page the server says cannot
    /// take a child — filing a page under one is what a move *is*, and `childrenCreate` is the
    /// ability every other "put a page here" affordance reads (`addSubpageAction`, the drawer's
    /// New page, the editor's Subpages section). A response that never named the ability is kept:
    /// `childrenCreate` decodes to false there too, and reading silence as a refusal would empty
    /// the picker for a server that simply does not send it.
    private func offeredDestinations(from results: [Document]) -> [Document] {
        otherRoots(in: results).filter {
            !$0.abilities.statesChildrenCreate || $0.abilities.childrenCreate
        }
    }

    private func otherRoots(in results: [Document]) -> [Document] {
        results.filter { candidate in
            candidate.depth == 1 && candidate.id != documentID
                && !(saveCoordinator?.isListablePendingDelete(
                    documentID: candidate.id, currentUserID: signedInUser.userID) ?? false)
        }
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
