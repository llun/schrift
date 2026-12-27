import Foundation

/// The document's page on the server, exactly as the app reaches it: the signed-in
/// origin as it stands (scheme, host and port — `siteOrigin`, so a `http://localhost:8071`
/// server keeps its scheme and its port), plus the canonical `/docs/<id>/` path.
func documentShareURL(serverOrigin: String, documentID: UUID) -> URL? {
    URL(string: "\(serverOrigin)/docs/\(documentID.uuidString.lowercased())/")
}

@MainActor
@Observable
final class OptionsViewModel {
    private var originalIsFavorite: Bool
    private let saveCoordinator: DocumentSaveCoordinator?
    private let signedInUser: SignedInUserStore
    var isFavorite: Bool {
        get {
            saveCoordinator?.pins.value(
                for: documentID, fallback: originalIsFavorite, ownerUserID: signedInUser.userID, fetchedAt: -1)
                ?? originalIsFavorite
        }
        set { originalIsFavorite = newValue }
    }
    var isDeleting = false
    private var actionErrorKey: L10nKey?
    var errorKey: L10nKey? {
        get { actionErrorKey ?? saveCoordinator?.pins.failure(for: documentID, ownerUserID: signedInUser.userID) }
        set { actionErrorKey = newValue }
    }
    private(set) var didDelete = false

    /// Whether the deletion `didDelete` reports was **queued** rather than made.
    ///
    /// The screen has to tell the two apart, and only at this moment: a completed delete
    /// tears everything down, while a queued one must leave the draft, the create record and
    /// the caches exactly where they are, because they are what the undo restores. See
    /// `EditorViewModel.handleDidQueueDelete`.
    private(set) var didQueueDelete = false

    private let client: DocsAPIClient
    private let documentID: UUID
    private let pinRow: Document?
    /// Sub-pages the open editor already knows of, which a missing or stale `pinRow` does not
    /// carry. Read live, so a list fetched after this sheet opened still counts.
    private let knownServerSubpages: @MainActor () -> Bool

    /// Hands whatever the open editor has not yet sent to the save coordinator, so a copy made
    /// now carries this device's edits. Nil where there is no editor to flush (a list's Options).
    private let flushPendingSave: @MainActor () -> Void

    /// Whether a Duplicate is on the wire: the row says so and a second tap does nothing.
    private(set) var isDuplicating = false
    /// The copy the server made, once it did. The presenter opens it — a copy opens for reading,
    /// like any page, not in typing mode.
    private(set) var duplicatedDocument: Document?

    /// The delete/pin ladder itself, shared with every list surface that offers the same two
    /// verbs from a swipe. This view model keeps only the translation into screen state —
    /// `didDelete`, `didQueueDelete`, `errorKey`, `isDeleting` — which is the part that is
    /// genuinely Options-specific.
    private let actions: DocumentActions

    init(
        client: DocsAPIClient, documentID: UUID, isFavorite: Bool,
        saveCoordinator: DocumentSaveCoordinator? = nil,
        signedInUser: SignedInUserStore = SignedInUserStore(),
        pinRow: Document? = nil,
        knownServerSubpages: @escaping @MainActor () -> Bool = { false },
        flushPendingSave: @escaping @MainActor () -> Void = {}
    ) {
        self.client = client
        self.documentID = documentID
        self.pinRow = pinRow?.id == documentID ? pinRow : nil
        self.knownServerSubpages = knownServerSubpages
        self.originalIsFavorite = isFavorite
        self.saveCoordinator = saveCoordinator
        self.signedInUser = signedInUser
        self.flushPendingSave = flushPendingSave
        self.actions = DocumentActions(
            client: client, saveCoordinator: saveCoordinator, signedInUser: signedInUser)
    }

    func toggleFavorite(isOffline: Bool = false) async {
        errorKey = nil
        switch await actions.setFavorite(
            documentID: documentID, isFavorite: !isFavorite, row: pinRow, isOffline: isOffline)
        {
        case .changed(let value): isFavorite = value
        case .queued: break
        case .failed: errorKey = .options_error_toggle_favorite
        }
    }

    /// This document exists only on this device — every server-addressed row must be hidden.
    var isLocalDocument: Bool { actions.isLocalDocument(documentID) }

    /// What the server says this document allows, and so which of Move/Delete the sheet and the
    /// Mac menu offer. Nil when the screen was opened without a row to ask (a link with no list
    /// entry), which hides both — the same fail-closed rule Add a subpage and Share follow.
    var abilities: DocumentAbilities? { pinRow?.abilities }

    /// Whether deleting this document also throws away sub-pages that exist nowhere else, so
    /// the confirmation can say so. Not gated on `isLocalDocument`: a *checkpointed* record is
    /// met under its server id, and its sub-pages still go with it.
    var hasLocalSubpages: Bool { actions.hasLocalSubpages(documentID) }

    /// Whether the server holds sub-pages under this document, so the confirmation can say they
    /// go with it. From the row that opened the screen when it carries a count, and from the
    /// open editor's own fetched sub-page list when the row is missing or stale — fetched
    /// rows only, never this device's unsynced children, which this delete does not take.
    var hasServerSubpages: Bool {
        (pinRow?.numchild ?? 0) > 0 || knownServerSubpages() || actions.hasReceivedSubpages(documentID)
    }

    /// Whether Duplicate asks which pages to take. A sub-page created here and not sent yet counts:
    /// the page shows it, so a copy without it must be the user's choice.
    var asksAboutSubpages: Bool {
        hasServerSubpages
            || saveCoordinator?.pendingLocalDocuments(parentID: documentID, currentUserID: signedInUser.userID)
                .isEmpty == false
    }

    /// Copies the page on the server, and only once everything this device holds for it is
    /// there too: a copy made from a stale body silently misses the edits that are still here.
    ///
    /// A page with sub-pages asks first (`asksAboutSubpages`), so `withDescendants` is the
    /// answer to that question; one without them is copied on the tap. Offline, and with work
    /// that would not land, nothing is sent and `errorKey` says why.
    func duplicate(withDescendants: Bool, isOffline: Bool = false) async {
        guard !isDuplicating, !isOffline else { return }
        isDuplicating = true
        errorKey = nil
        duplicatedDocument = nil
        defer { isDuplicating = false }
        flushPendingSave()
        if let saveCoordinator {
            // Bounded: a save that never settles is refused rather than waited on forever.
            await saveCoordinator.awaitSaveSettled(documentID: documentID, timeout: .seconds(3))
            guard !saveCoordinator.holdsUnsentEdits(documentID: documentID) else {
                errorKey = .options_error_duplicate_unsaved
                return
            }
        }
        let isCurrent = saveCoordinator?.signInIsCurrent?()
        do {
            let copy = try await DocsAPIClient.$saveIsCurrent.withValue(isCurrent) {
                // Sub-pages are copied from the server too, so their unsent edits count as well.
                if withDescendants, try await subtreeHoldsUnsentEdits() { return nil as Document? }
                return try await client.duplicateDocument(
                    documentID: documentID, withDescendants: withDescendants)
            }
            guard isCurrent?() != false else { return }
            if copy == nil { errorKey = .options_error_duplicate_unsaved }
            duplicatedDocument = copy
        } catch {
            guard isCurrent?() != false else { return }
            errorKey = .options_error_duplicate
        }
    }

    /// Asks the server where each page with unsent edits sits, since this device may never have
    /// listed the level it is on. Usually there is none, and nothing is asked.
    private func subtreeHoldsUnsentEdits() async throws -> Bool {
        let pages = saveCoordinator?.serverPagesWithUnsentEdits() ?? []
        guard !pages.isEmpty else { return false }
        // A page created here under this one: the server has nothing of it to copy.
        guard !pages.contains(documentID) else { return true }
        let root = try await client.document(documentID: documentID).path
        for page in pages {
            do {
                // A page's path starts with the path of every page above it.
                if try await client.document(documentID: page).path.hasPrefix(root) { return true }
            } catch DocsAPIError.notFound, DocsAPIError.forbidden {
                continue  // Not a page this account can copy.
            }
        }
        return false
    }

    func delete() async {
        isDeleting = true
        errorKey = nil
        defer { isDeleting = false }
        switch await actions.delete(documentID: documentID) {
        case .deleted:
            didDelete = true
        case .queued:
            // The screen pops either way; `didQueueDelete` is what tells it to leave the
            // draft, the record and the caches alone, because they are what the undo restores.
            didQueueDelete = true
            didDelete = true
        case .failed:
            errorKey = .options_error_delete
        }
    }
}
