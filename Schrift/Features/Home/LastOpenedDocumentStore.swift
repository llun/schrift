import Foundation

/// What the split view should do with the document it remembered for this account and server.
enum LastOpenedDocumentRestore: Equatable {
    /// Nothing remembered: leave the blank page alone.
    case none
    /// Remembered and not queued for deletion: open it.
    case open(UUID)
    /// Its deletion is queued: forget it and show the blank page.
    case forget
}

/// The restore decision, pure so it can be tested without a view.
///
/// The loaded lists are deliberately not an existence check: a remembered document may be a
/// subpage, a row past the first page, or a search result, so "not in the lists" is no
/// evidence it is gone — the restorer fetches its real `Document` by id instead. Only a
/// queued deletion is a real local "gone" signal.
func lastOpenedDocumentRestore(
    remembered: UUID?, isPendingDelete: (UUID) -> Bool
) -> LastOpenedDocumentRestore {
    guard let remembered else { return .none }
    guard !isPendingDelete(remembered) else { return .forget }
    return .open(remembered)
}

/// The last document opened on this account and server, so the split view can reopen it at
/// launch instead of the blank "Select a document" page.
///
/// Keyed by account and server, like `ReadingPositionStore`: with no known account nothing is
/// read or saved, and one account never reopens another's document. **Cleared on sign-out**
/// (RootView's `onSignOut`), so a handover starts blank.
final class LastOpenedDocumentStore {
    private static let key = "dev.llun.Schrift.lastOpenedDocuments"

    private let userDefaults: UserDefaults
    private let signedInUser: SignedInUserStore
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        self.signedInUser = SignedInUserStore(userDefaults: userDefaults)
        self.encoder = JSONEncoder()
        self.decoder = JSONDecoder()
    }

    func documentID(serverOrigin: String) -> UUID? {
        guard let key = accountKey(serverOrigin: serverOrigin) else { return nil }
        return loadEntries()[key]
    }

    func remember(_ documentID: UUID, serverOrigin: String) {
        guard let key = accountKey(serverOrigin: serverOrigin) else { return }
        var entries = loadEntries()
        guard entries[key] != documentID else { return }
        entries[key] = documentID
        saveEntries(entries)
    }

    func forget(serverOrigin: String) {
        guard let key = accountKey(serverOrigin: serverOrigin) else { return }
        var entries = loadEntries()
        guard entries.removeValue(forKey: key) != nil else { return }
        saveEntries(entries)
    }

    /// Drops the entry only if it still names `documentID`, so a stale 404/403 from an
    /// in-flight restore never wipes a newer document the user selected meanwhile.
    func forget(documentID: UUID, serverOrigin: String) {
        guard let key = accountKey(serverOrigin: serverOrigin) else { return }
        var entries = loadEntries()
        guard entries[key] == documentID else { return }
        entries.removeValue(forKey: key)
        saveEntries(entries)
    }

    func removeAll() {
        userDefaults.removeObject(forKey: Self.key)
    }

    private func accountKey(serverOrigin: String) -> String? {
        guard let owner = signedInUser.userID else { return nil }
        var origin = serverOrigin.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while origin.hasSuffix("/") { origin.removeLast() }
        return "\(owner.uuidString.lowercased())|\(origin)"
    }

    private func loadEntries() -> [String: UUID] {
        guard let data = userDefaults.data(forKey: Self.key),
            let entries = try? decoder.decode([String: UUID].self, from: data)
        else { return [:] }
        return entries
    }

    private func saveEntries(_ entries: [String: UUID]) {
        guard let data = try? encoder.encode(entries) else { return }
        userDefaults.set(data, forKey: Self.key)
    }
}

/// Runs the restore once per process, and remembers what the split view opens.
///
/// A selection already on screen — a deep link, a shared document, or the user's own tap —
/// wins: the restorer then does nothing and never overrides it.
@MainActor
final class LastOpenedDocumentRestorer {
    private let store: LastOpenedDocumentStore
    /// Once per process, not per view: the split view is rebuilt when the size class flips
    /// compact↔regular, and a rebuilt one must not restore again. Sign-out clears it.
    private static var attempted = false

    init(store: LastOpenedDocumentStore = LastOpenedDocumentStore()) {
        self.store = store
    }

    /// Resolves the last document opened on this account and server into its real `Document`
    /// row, or nil to keep the blank page.
    ///
    /// Reuses a row the loaded lists or cache already hold; otherwise fetches the real document
    /// by id (`GET documents/{id}/`, wrapped in `DocsAPIClient.refusalRead`) so no synthetic row
    /// is ever fabricated. A JSON 404/403, or a page in the trash, forgets it; any transient or
    /// offline failure keeps it remembered for the next launch. A selection already on screen — or
    /// made while the fetch is in flight — wins and drops the result.
    func restore(
        serverOrigin: String,
        client: DocsAPIClient,
        isOffline: @MainActor () -> Bool = { false },
        hasSelection: @MainActor () -> Bool,
        isPendingDelete: @MainActor (UUID) -> Bool,
        knownDocument: @MainActor (UUID) -> Document?,
        signIn: (@Sendable () -> Bool)? = nil
    ) async -> Document? {
        guard !Self.attempted else { return nil }
        Self.attempted = true
        guard !hasSelection() else { return nil }
        let remembered = store.documentID(serverOrigin: serverOrigin)
        let pendingDelete = remembered.map(isPendingDelete) ?? false
        let documentID: UUID
        switch lastOpenedDocumentRestore(remembered: remembered, isPendingDelete: { _ in pendingDelete }) {
        case .none:
            return nil
        case .forget:
            store.forget(serverOrigin: serverOrigin)
            return nil
        case .open(let id):
            documentID = id
        }
        if let known = knownDocument(documentID) {
            return known
        }
        guard !isOffline() else { return nil }
        do {
            let fetched = try await DocsAPIClient.refusalRead(signIn: signIn) {
                try await client.document(documentID: documentID)
            }
            guard !Task.isCancelled, signIn?() != false, !isOffline(), !hasSelection(),
                fetched.id == documentID
            else { return nil }
            if isPendingDelete(documentID) || fetched.isInTrash {
                store.forget(documentID: documentID, serverOrigin: serverOrigin)
                return nil
            }
            return fetched
        } catch let error as DocsAPIError where error == .notFound || error == .forbidden {
            if !Task.isCancelled, signIn?() != false, !isOffline(), !hasSelection() {
                store.forget(documentID: documentID, serverOrigin: serverOrigin)
            }
            return nil
        } catch {
            return nil
        }
    }

    /// Forgets a restored page the server says is in the trash, for the next launch. A saved row
    /// opens without a request, so it can predate a deletion made elsewhere. The page stays open
    /// now: it may hold unsent edits. No answer is not a yes.
    func forgetIfInTrash(
        _ documentID: UUID, serverOrigin: String, client: DocsAPIClient, signIn: (@Sendable () -> Bool)? = nil
    ) async {
        let document = try? await DocsAPIClient.refusalRead(signIn: signIn) {
            try await client.document(documentID: documentID)
        }
        guard let document, document.id == documentID, document.isInTrash, signIn?() != false else { return }
        store.forget(documentID: documentID, serverOrigin: serverOrigin)
    }

    /// A handover starts blank: the next account's launch restores its own document.
    static func resetAfterSignOut() {
        attempted = false
    }

    func remember(_ documentID: UUID, serverOrigin: String) {
        store.remember(documentID, serverOrigin: serverOrigin)
    }

    func forget(serverOrigin: String) {
        store.forget(serverOrigin: serverOrigin)
    }

    func forget(documentID: UUID, serverOrigin: String) {
        store.forget(documentID: documentID, serverOrigin: serverOrigin)
    }
}
