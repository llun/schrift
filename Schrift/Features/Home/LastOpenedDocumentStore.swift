import Foundation

/// What the split view should do with the document it remembered for this account and server.
enum LastOpenedDocumentRestore: Equatable {
    /// Nothing remembered: leave the blank page alone.
    case none
    /// Remembered, but the list is not this account's own answer yet — wait for it rather than
    /// treating "not fetched" as "gone".
    case wait
    /// The list is this account's answer and holds the document: open it.
    case open(UUID)
    /// The list is this account's answer and no longer holds the document, or its deletion is
    /// queued: forget it and show the blank page.
    case forget
}

/// The restore decision, pure so it can be tested without a view.
///
/// `listIsKnown` is what separates "gone" from "not fetched yet": only a list that is this
/// account's own answer can say a document is missing. A document whose deletion is queued is
/// treated as gone — opening it would only show the struck-through read-only page.
func lastOpenedDocumentRestore(
    remembered: UUID?, listIsKnown: Bool, contains: (UUID) -> Bool, isPendingDelete: (UUID) -> Bool
) -> LastOpenedDocumentRestore {
    guard let remembered else { return .none }
    guard listIsKnown else { return .wait }
    guard contains(remembered), !isPendingDelete(remembered) else { return .forget }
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

/// Runs the restore once per launch, and remembers what the split view opens.
///
/// A selection already on screen — a deep link, a shared document, or the user's own tap —
/// wins: the restorer then does nothing and never overrides it. A list that is not this
/// account's answer yet leaves the remembered id in place for the next attempt.
final class LastOpenedDocumentRestorer {
    private let store: LastOpenedDocumentStore
    private var attempted = false

    init(store: LastOpenedDocumentStore = LastOpenedDocumentStore()) {
        self.store = store
    }

    /// The document to select now, or nil. Forgets a remembered document the list no longer
    /// holds, and returns nil for it.
    func restore(
        serverOrigin: String, hasSelection: Bool, listIsKnown: Bool,
        contains: (UUID) -> Bool, isPendingDelete: (UUID) -> Bool
    ) -> UUID? {
        guard !attempted else { return nil }
        if hasSelection {
            attempted = true
            return nil
        }
        switch lastOpenedDocumentRestore(
            remembered: store.documentID(serverOrigin: serverOrigin), listIsKnown: listIsKnown,
            contains: contains, isPendingDelete: isPendingDelete)
        {
        case .none:
            attempted = true
            return nil
        case .wait:
            return nil
        case .forget:
            attempted = true
            store.forget(serverOrigin: serverOrigin)
            return nil
        case .open(let documentID):
            attempted = true
            return documentID
        }
    }

    func remember(_ documentID: UUID, serverOrigin: String) {
        store.remember(documentID, serverOrigin: serverOrigin)
    }

    func forget(serverOrigin: String) {
        store.forget(serverOrigin: serverOrigin)
    }
}
