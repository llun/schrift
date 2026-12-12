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
/// The loaded lists are deliberately not consulted: a remembered document may be a subpage, a
/// row past the first page, or a search result, so "not in the lists" is no evidence it is
/// gone. The editor loads it by id, and its own 404/403 path forgets it. Only a queued
/// deletion is a real "gone" signal — opening it would show the struck-through read-only page.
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

    /// The document to select now, or nil. Forgets a remembered document whose deletion is
    /// queued, and returns nil for it.
    func restore(
        serverOrigin: String, hasSelection: Bool, isPendingDelete: (UUID) -> Bool
    ) -> UUID? {
        guard !Self.attempted else { return nil }
        Self.attempted = true
        guard !hasSelection else { return nil }
        switch lastOpenedDocumentRestore(
            remembered: store.documentID(serverOrigin: serverOrigin), isPendingDelete: isPendingDelete)
        {
        case .none:
            return nil
        case .forget:
            store.forget(serverOrigin: serverOrigin)
            return nil
        case .open(let documentID):
            return documentID
        }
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
}
