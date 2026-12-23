import Foundation

/// One rendered line of the pages tree: a document, how deep it sits, and
/// whether it can and does show its children.
struct PagesTreeRow: Equatable, Identifiable {
    let document: Document
    /// The level this row was reached through. Part of the row's identity, not
    /// decoration: the tree is drawn from a session-local dictionary of levels,
    /// so a document the server has since re-parented can still be cached under
    /// its old parent while the new one lists it too. Keyed on the document id
    /// alone those two rows collide in `ForEach`, which is undefined behaviour;
    /// keyed on the pair they are simply two rows, as they appear.
    let parentID: UUID
    let depth: Int
    /// From the server's `numchild`, so a disclosure arrow appears without
    /// having to fetch a level first — or, failing that, from a level we already
    /// hold. The second half is not redundant: a page created on this device has
    /// `numchild: 0` (it has no server bookkeeping at all), and so does a synced
    /// document whose only children were created here, so `numchild` alone draws
    /// both as leaves with no way to open them.
    let hasChildren: Bool
    let isExpanded: Bool

    var id: TreePath { TreePath(parentID: parentID, documentID: document.id) }

    struct TreePath: Hashable {
        let parentID: UUID
        let documentID: UUID
    }
}

/// Flattens the loaded tree into the rows to draw, depth-first.
///
/// Pure, and the whole layout rule lives here: a node contributes its children
/// only when it is expanded *and* they have been loaded. An expanded node whose
/// children are still in flight simply contributes nothing yet — the row itself
/// shows the spinner — so a slow level never collapses the levels above it.
///
/// `visited` guards against a cycle in the server's tree: a document that
/// somehow appears beneath itself would otherwise recurse until the stack runs
/// out. The data should never contain one; this is the same defensiveness the
/// Yjs layers apply to anything server-shaped.
func pagesTreeRows(
    parentID: UUID,
    children: [UUID: [Document]],
    expanded: Set<UUID>,
    depth: Int = 0,
    visited: Set<UUID> = []
) -> [PagesTreeRow] {
    guard !visited.contains(parentID) else { return [] }
    let visited = visited.union([parentID])

    return (children[parentID] ?? []).flatMap { document -> [PagesTreeRow] in
        let isExpanded = expanded.contains(document.id)
        let row = PagesTreeRow(
            document: document,
            parentID: parentID,
            depth: depth,
            // Additive: a stale `numchild` on a level that has since been fetched empty keeps
            // its arrow, exactly as before.
            hasChildren: document.numchild > 0 || !(children[document.id] ?? []).isEmpty,
            isExpanded: isExpanded
        )
        guard isExpanded else { return [row] }
        return [row]
            + pagesTreeRows(
                parentID: document.id, children: children, expanded: expanded,
                depth: depth + 1, visited: visited)
    }
}

/// The document tree behind the editor's Pages drawer.
///
/// Levels load lazily: opening the drawer fetches the root's children, and each
/// expand fetches that node's. Every level is served from
/// `DocumentChildrenCacheStore` first, which is what makes the drawer work
/// offline — it is the same store the editor's own Subpages list fills, so a
/// document you have opened already has its level cached.
@MainActor
@Observable
final class PagesTreeViewModel {
    private(set) var children: [UUID: [Document]] = [:]
    private(set) var expanded: Set<UUID> = []
    /// Parents with a fetch in flight, so a row can show progress and a second
    /// tap can't start a duplicate request.
    private(set) var loading: Set<UUID> = []
    /// Levels whose fetch failed with nothing cached to fall back on. Per node,
    /// not one shared flag: a success anywhere else in the tree must not clear a
    /// message about a level the user is still looking at.
    private(set) var failedLoads: Set<UUID> = []
    /// A failed *create*, which is about the action rather than any one level.
    private(set) var createErrorKey: L10nKey?

    /// The one message the drawer shows. A failed create is the more recent and
    /// more explicit of the two, so it wins.
    var errorKey: L10nKey? {
        createErrorKey ?? (failedLoads.isEmpty ? nil : .pages_error_load)
    }

    let rootID: UUID
    private let client: DocsAPIClient
    let cache: DocumentChildrenCacheStore
    private let userDefaults: UserDefaults
    /// Per level, bumped by anything that edits it locally. A fetch captures it
    /// before awaiting and drops its result if it changed, so a snapshot taken
    /// before a create can't overwrite the level the create just added to.
    private var mutations: [UUID: Int] = [:]
    /// Documents this tree saw gain a child into a level it never loaded (a move or a create), so a
    /// Mac sidebar list row whose `numchild` predates it still shows its disclosure arrow.
    private var gainedChildren: Set<UUID> = []
    /// Levels asked to `reload` while a fetch was already in flight; fetched again when it lands.
    private var pendingReloads: Set<UUID> = []

    /// Optional: nil simply means "no offline-create fallback here", which is what every
    /// existing caller and `#Preview` gets.
    private let saveCoordinator: DocumentSaveCoordinator?
    private let signedInUser: SignedInUserStore
    /// Whether the page a create would be filed under is one the server says is gone. The
    /// editor owns that state; the drawer only asks. Defaults to "never", which is what a
    /// caller with no editor behind it (tests, previews) gets.
    private let isParentUnavailable: (UUID) -> Bool

    /// The shared delete ladder, the same one the Options sheet goes through.
    private let actions: DocumentActions

    init(
        rootID: UUID,
        client: DocsAPIClient,
        cache: DocumentChildrenCacheStore? = nil,
        userDefaults: UserDefaults = .standard,
        saveCoordinator: DocumentSaveCoordinator? = nil,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        isParentUnavailable: @escaping (UUID) -> Bool = { _ in false }
    ) {
        self.rootID = rootID
        self.client = client
        self.cache = cache ?? DocumentChildrenCacheStore(serverOrigin: client.serverOrigin)
        self.userDefaults = userDefaults
        self.saveCoordinator = saveCoordinator
        self.signedInUser = signedInUser
        self.isParentUnavailable = isParentUnavailable
        self.actions = DocumentActions(
            client: client, saveCoordinator: saveCoordinator, signedInUser: signedInUser)
        // The drawer strikes rows through like the other four surfaces, so it owes the same
        // drop when a deletion lands. Its own hazard is sharper: this view model is `@State`
        // on the editor and outlives the drawer, and a non-root level is refetched only when
        // its node is toggled — so a closed-and-reopened drawer would show the row again,
        // un-struck, indefinitely.
        saveCoordinator?.observeDocumentDeleted(self) { [weak self] documentID in
            self?.dropDeletedPage(documentID)
        }
        // A move rearranges exactly what this drawer draws, so it owes the same reaction —
        // and the same hazard applies with more force: a level here is refetched only when its
        // node is toggled, so a row left in its old level survives for as long as the drawer
        // is open.
        saveCoordinator?.observeDocumentMoved(self) { [weak self] event in
            self?.movePage(event)
        }
    }

    /// Delete a page from the drawer.
    ///
    /// The drawer's **root** row is the document the drawer lives inside and carries no
    /// delete action — deleting it from a gesture inside itself would tear down the presenter
    /// mid-interaction, and the Options sheet already owns that verb with its confirmation and
    /// its pop. This guard is the backstop for that.
    ///
    /// Nothing removes the row here: `dropDeletedPage` — registered in `init` — is the single
    /// writer for `children`, and it bumps `mutations` for every loading level so an in-flight
    /// `listChildren` cannot restore the row.
    func deletePage(_ document: Document) async {
        guard document.id != rootID else { return }
        createErrorKey = nil
        switch await actions.delete(documentID: document.id) {
        case .deleted, .queued:
            break
        case .failed:
            createErrorKey = .options_error_delete
        }
    }

    /// A page whose deletion has landed leaves every level that held it. The children cache is
    /// purged by the coordinator; `children` is this view model's own copy.
    private func dropDeletedPage(_ documentID: UUID) {
        for (parentID, documents) in children where documents.contains(where: { $0.id == documentID }) {
            children[parentID] = documents.filter { $0.id != documentID }
        }
        children[documentID] = nil
        expanded.remove(documentID)
        failedLoads.remove(documentID)
        // **The drop must survive every fetch in flight** — invariant 0b. A `listChildren`
        // issued before the DELETE landed completes after it and writes both `children[parent]`
        // and the shared cache entry the coordinator just purged, restoring the row un-struck
        // and durably.
        //
        // Bumped for **every** loading level, not only the ones that already hold the row: the
        // unprotected case is the common one, a level being fetched for the first time
        // (`children[parent] == nil`), where the row is in the response and in nothing else
        // yet. The deleted document's own level is included, or an in-flight fetch of *its*
        // children re-creates the cache entry `childrenCache.remove(parentID:)` just dropped.
        for parentID in loading { mutations[parentID, default: 0] += 1 }
        mutations[documentID, default: 0] += 1
    }

    /// A page whose move has landed leaves the level it was in and joins the one it went to.
    ///
    /// Deliberately much narrower than `dropDeletedPage`: the document still exists, so
    /// `children[documentID]`, `expanded` and `failedLoads` all stay — its own subtree moved
    /// with it and is exactly as valid as it was.
    private func movePage(_ event: DocumentMoveEvent) {
        for (parentID, documents) in children where documents.contains(where: { $0.id == event.documentID }) {
            children[parentID] = documents.filter { $0.id != event.documentID }
        }
        if let newParentID = event.newParentID, let row = event.row, var level = children[newParentID],
            !level.contains(where: { $0.id == event.documentID })
        {
            level.append(row)
            children[newParentID] = level
        } else if let newParentID = event.newParentID {
            gainedChildren.insert(newParentID)
        }
        // A level that was never loaded stays nil — never fabricated. The coordinator has
        // already written the shared cache, which is what `load(parentID:)` seeds from when
        // the node is first expanded.
        //
        // **Invariant 0b, for every level being fetched right now**, not just the two this
        // move names: a `listChildren` issued before the move completes after it and would
        // write both the array and the cache entry — restoring the row to the old parent, or
        // installing a new-parent level that predates the arrival.
        //
        // This one loop is sufficient, and the new parent needs no bump of its own:
        // `load(parentID:)` inserts into `loading` *before* it reads `mutations`, so a level
        // being fetched is already in this set, and one that is not being fetched re-reads
        // `mutations` when its load starts.
        for parentID in loading { mutations[parentID, default: 0] += 1 }
    }

    var rows: [PagesTreeRow] {
        pagesTreeRows(parentID: rootID, children: mergedChildren, expanded: expanded)
    }

    /// The rows under any level, for the Mac sidebar, whose top level is a document list rather
    /// than `rootID`.
    func rows(under parentID: UUID) -> [PagesTreeRow] {
        pagesTreeRows(parentID: parentID, children: mergedChildren, expanded: expanded)
    }

    /// Whether a list row (not itself a tree row) shows a disclosure arrow: the same rule
    /// `pagesTreeRows` gives a tree row.
    func hasChildren(_ document: Document) -> Bool {
        // `hasLocalChildren` rather than `mergedChildren`: this runs once per sidebar row, and only
        // a level that has local pages pays for a draft decode.
        document.numchild > 0 || gainedChildren.contains(document.id)
            || !(children[document.id] ?? []).isEmpty || hasLocalChildren(of: document.id)
    }

    func isExpanded(_ documentID: UUID) -> Bool { expanded.contains(documentID) }

    /// Refetches every expanded level, e.g. when the Mac sidebar's open document changes, so a
    /// subpage renamed or added in the editor shows here.
    func reloadExpanded() async {
        // `expanded` is a value: the loop walks a copy, whatever the fetches change. `load`, not
        // `reload`: a level already being fetched is fresh enough, and Add a subpage's own reload is
        // usually that fetch (opening the new page is what changes the open document).
        for parentID in expanded { await load(parentID: parentID) }
    }

    /// Refetches one level, e.g. after `addPage` under a level that was never loaded.
    func reload(parentID: UUID) async {
        // A fetch in flight predates whatever prompted this: its answer is discarded (or a failed
        // refetch would find a stale level and stay silent) and the level is fetched again.
        if loading.contains(parentID) {
            pendingReloads.insert(parentID)
            mutations[parentID, default: 0] += 1
        }
        await load(parentID: parentID)
    }

    /// The loaded levels with this device's own unsynced pages folded in, at **read** time.
    ///
    /// Never written back into `children` or the cache. A level fetch replaces its array and
    /// its cache entry wholesale, so an inserted synthetic vanishes on the next successful
    /// load — and a *persisted* one is worse than useless: `DocumentChildrenCacheStore` is
    /// neither account-scoped nor cleared on sign-out, so it would serve the previous user's
    /// document to the next. Merging on every read is what survives both, and only for the
    /// owner, since `pendingLocalDocumentsByParent` is session-scoped.
    ///
    /// The same merge `EditorViewModel.mergedSubpages` does one screen over. Without it a page
    /// created here vanished from the drawer on any view-model recreation or level refetch,
    /// while still showing in the parent's Subpages list — which was already recorded as owed.
    private var mergedChildren: [UUID: [Document]] {
        guard let saveCoordinator else { return children }
        // Read so `@Observable` re-runs the body when a page is minted or migrates.
        _ = saveCoordinator.pendingCreatesVersion
        let local = saveCoordinator.pendingLocalDocumentsByParent(currentUserID: signedInUser.userID)
        guard !local.isEmpty else { return children }
        var merged = children
        for (parentID, documents) in local {
            // A local child is a real answer about this device, so it makes an unfetched level
            // known — which is what lets an expanded local page show what is filed under it
            // without a request that could only 404.
            merged[parentID] = mergedWithLocalDocuments(fetched: children[parentID] ?? [], local: documents)
        }
        return merged
    }

    /// Whether this row is a page created on this device. Its record says `destroy`/`move` are
    /// false — what the server would allow for an id it has never seen — while both work here,
    /// so the row's actions ask this instead.
    func isLocalDocument(_ document: Document) -> Bool {
        actions.isLocalDocument(document.id)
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
        saveCoordinator?.isListablePendingDelete(
            documentID: document.id, currentUserID: signedInUser.userID) ?? false
    }

    /// Loads the root level. Safe to call on every appearance — a level already
    /// loaded is refreshed silently rather than cleared and re-fetched.
    func loadRoot() async {
        // A reopened drawer is a fresh start for a failed *action*: the view
        // model outlives the drawer (it is `@State` on the editor), so a create
        // that failed once would otherwise keep saying so over every later
        // opening, including ones that never tried to create anything. Cleared
        // here rather than on any successful load, which would let an unrelated
        // level's fetch erase a message the user is still reading.
        createErrorKey = nil
        await load(parentID: rootID)
    }

    func toggle(_ document: Document) async {
        if expanded.contains(document.id) {
            expanded.remove(document.id)
            return
        }
        expanded.insert(document.id)
        // Only the first expand fetches; later ones render what is already here
        // and revalidate silently.
        await load(parentID: document.id)
    }

    /// Cache first, then the network. A failed fetch keeps whatever the cache
    /// gave us and says so, rather than emptying a level the user can see.
    private func load(parentID: UUID) async {
        await fetchLevel(parentID: parentID)
        while !Task.isCancelled, !loading.contains(parentID), pendingReloads.remove(parentID) != nil {
            await fetchLevel(parentID: parentID)
        }
        // A cancelled load runs no refetch, so it must not leave one queued: the catch below treats
        // a queued level as someone else's to settle.
        if Task.isCancelled { pendingReloads.remove(parentID) }
    }

    private func fetchLevel(parentID: UUID) async {
        if children[parentID] == nil, let cached = cache.children(for: parentID) {
            children[parentID] = cached
        }
        // A client-minted id 404s, which would land this level in `failedLoads` — a retry
        // affordance for something that can never load. The editor's own `loadChildren`
        // carries the same guard; this sibling was missed, so opening the drawer on a
        // locally-created document issued a doomed request.
        if saveCoordinator?.isPendingCreate(documentID: parentID) == true { return }
        // "Work offline" (Profile > Preferences): serve the cached tree and
        // never hit the network, the same contract the document lists honour.
        // Read through the injected defaults, never the singleton.
        guard !userDefaults.bool(forKey: "schrift.workOffline") else { return }
        guard !loading.contains(parentID) else { return }
        loading.insert(parentID)
        defer { loading.remove(parentID) }

        let mutation = mutations[parentID] ?? 0
        let pinRevision = saveCoordinator?.pins.revision ?? -1
        let pinOwner = signedInUser.userID
        do {
            let fetched = try await client.listChildren(documentID: parentID).results
            // A create landed while this was in flight, so this snapshot
            // predates the new child: dropping it keeps the child on screen.
            guard mutation == mutations[parentID] ?? 0 else { return }
            if children[parentID] != fetched { children[parentID] = fetched }
            saveCoordinator?.pins.didReadFlags(fetched, ownerUserID: pinOwner, fetchedAt: pinRevision)
            cache.save(fetched, for: parentID)
            failedLoads.remove(parentID)
            gainedChildren.remove(parentID)
        } catch {
            // Never treat a failure here as the document being gone: this is a
            // *different* document's children, and the editor behind the drawer
            // must not be torn down over it.
            //
            // A level whose only children are this device's own is not empty either, so it gets
            // the same silence a cached level gets: the merge has something real to render, and
            // collapsing would hide a page the user created here — while an error message about
            // a level that is showing its contents is simply wrong. Reachable the moment a
            // sub-page is created offline under a synced document, which is the ordinary way
            // one is created at all.
            guard children[parentID] == nil, !hasLocalChildren(of: parentID) else { return }
            // A stale fetch with a refetch queued behind it learned nothing: the refetch decides.
            guard Task.isCancelled || !pendingReloads.contains(parentID) else { return }
            // A cancelled load (the drawer closed mid-fetch) learned nothing: no error is shown for it
            // the next time the drawer opens (see Home's `load`). It still collapses, below.
            if !Task.isCancelled { failedLoads.insert(parentID) }
            // Collapse it again. Left expanded it would render as a node with no
            // children — indistinguishable from a leaf, and with no way back —
            // whereas collapsed it keeps its arrow, and tapping that is the retry.
            expanded.remove(parentID)
        }
    }

    /// Whether this device has pages of its own filed under `parentID`. Asked only on the
    /// failure path, where `pendingLocalDocuments` short-circuits before decoding any draft
    /// unless there really are some.
    private func hasLocalChildren(of parentID: UUID) -> Bool {
        guard let saveCoordinator else { return false }
        return
            !saveCoordinator
            .pendingLocalDocuments(parentID: parentID, currentUserID: signedInUser.userID)
            .isEmpty
    }

    /// True while `addPage` is running; the drawer's Add a subpage footer is disabled and a second call
    /// returns nil without a request. This view model has no `OnlineAvailability`, so unlike
    /// Home and the editor it still POSTs first on a path that is down.
    private(set) var isAddingPage = false

    /// Creates a child of `parent` and slots it into the open tree, so the new
    /// page appears where it belongs instead of only after a reload.
    func addPage(under parent: UUID) async -> Document? {
        guard !isAddingPage else { return nil }
        isAddingPage = true
        defer { isAddingPage = false }
        // **A page the server says is gone has no parent to file a child under.** The footer
        // hides that footer there; this is the guard behind it, and it runs before the local
        // mint below so a stray call cannot, offline, create a record naming a dead parent
        // that the probe later re-roots as a stray root page.
        if isParentUnavailable(parent) {
            createErrorKey = .editor_unavailable
            return nil
        }
        // Nothing may be filed inside a document whose deletion is queued — the twin of
        // `EditorViewModel.addSubpage`'s gate, and reachable from the same drawer whose level
        // fetch is already gated two lines away. Online this would POST
        // `documents/{tombstoned}/children/`; offline it would mint a record naming a doomed
        // parent, which the create pass holds until the deletion lands and the probe then
        // silently re-roots — a document the user never asked for, from a parent they threw away.
        if saveCoordinator?.isPendingDelete(documentID: parent) == true {
            // Not `pages_error_create` — "Please try again" invites a retry that cannot
            // succeed while the parent is on its way out. State the reason instead.
            createErrorKey = .editor_pending_delete
            return nil
        }
        let child: Document
        // A parent the server has never seen is minted straight away, with no request — the
        // same reasoning as `EditorViewModel.addSubpage`: the POST would address
        // `documents/{local-uuid}/children/` and take a 404, which is not retryable, so the
        // fallback below could never catch it. The replay orders the two creates.
        if let coordinator = saveCoordinator, coordinator.isPendingCreate(documentID: parent) {
            guard let ownerUserID = signedInUser.userID else {
                createErrorKey = .pages_error_create
                return nil
            }
            if coordinator.localCreateNeedsServerSetup {
                createErrorKey = .create_needs_online
                return nil
            }
            // No title, as Home's new document has none — see `EditorViewModel.addSubpage`.
            child = coordinator.createLocalDocument(
                title: "", parentID: parent, ownerUserID: ownerUserID)
            expanded.insert(parent)
            createErrorKey = nil
            // Nothing is appended: `children[parent]` is nil for a local page (its level is
            // never fetched and never cached), so the block below would decline anyway, and
            // `mergedChildren` is what puts the row on screen.
            return child
        }
        do {
            child = try await client.createChild(documentID: parent, title: "")
        } catch {
            // Same split as the editor's own "Add a subpage": a failure worth retrying falls
            // back to a local page (a `.network` timeout can hide an applied POST — the
            // accepted cost is one orphaned *empty* child) the replay sends later; a rejection
            // on the merits keeps the error.
            guard let apiError = error as? DocsAPIError, retryableSaveFailure(apiError),
                let coordinator = saveCoordinator, let ownerUserID = signedInUser.userID
            else {
                createErrorKey = .pages_error_create
                return nil
            }
            // Online, so "go online" would be the wrong advice: keep the create's own failure.
            if coordinator.localCreateNeedsServerSetup {
                createErrorKey = .pages_error_create
                return nil
            }
            // Returns *here* rather than falling through to the append below, exactly as the
            // local-parent branch does. `mergedChildren` supplies the row on every read, and
            // a synthetic pushed into `children[parent]` is one nothing can take back out:
            // `mergedChildren` returns `children` untouched once the record dies
            // (`guard !local.isEmpty`), so deleting this page left its row in the drawer
            // pointing at an id no record names. `mutations` is deliberately not bumped
            // either — that stamp defends an append we actually made.
            let local = coordinator.createLocalDocument(
                title: "", parentID: parent, ownerUserID: ownerUserID)
            expanded.insert(parent)
            createErrorKey = nil
            return local
        }
        expanded.insert(parent)
        // Only when the level is actually known (fetched or cached). Appending
        // to an unknown one would show — and durably cache — a fabricated
        // one-item level that hides the document's real children; the cache is
        // shared with the editor's own Subpages list, so that lie outlives the
        // drawer. Same rule, and the same reason, as `EditorViewModel.addSubpage`.
        if var updated = children[parent] {
            updated.append(child)
            children[parent] = updated
            // Never persist a synthetic — see `EditorViewModel.appendChild`. This cache is
            // shared with the editor's Subpages list and outlives sign-out, so a local child
            // written here is readable, editable and deletable by whoever signs in next.
            cache.save(
                updated.filter { saveCoordinator?.isPendingCreate(documentID: $0.id) != true },
                for: parent)
            // Bumped *here*, not on every create: the stamp exists to defend an
            // append we actually made. Bumping it when we declined to append
            // would block the in-flight fetch as well, and then neither writer
            // fills the level — it stays unknown, and the drawer says "no
            // subpages" about a document that just got one.
            mutations[parent, default: 0] += 1
        } else {
            gainedChildren.insert(parent)
        }
        createErrorKey = nil
        return child
    }
}
