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

    private let documentID: UUID
    private let pinRow: Document?
    /// Sub-pages the open editor already knows of, which a missing or stale `pinRow` does not
    /// carry. Read live, so a list fetched after this sheet opened still counts.
    private let knownServerSubpages: @MainActor () -> Bool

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
        knownServerSubpages: @escaping @MainActor () -> Bool = { false }
    ) {
        self.documentID = documentID
        self.pinRow = pinRow?.id == documentID ? pinRow : nil
        self.knownServerSubpages = knownServerSubpages
        self.originalIsFavorite = isFavorite
        self.saveCoordinator = saveCoordinator
        self.signedInUser = signedInUser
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
