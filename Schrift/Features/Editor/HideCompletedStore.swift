import Foundation

/// The most "Hide completed" preferences kept; the least recently turned on go first.
let hideCompletedCapacity = 200

/// `entries` with `savedAt` stored under `key`, trimmed to the `limit` most recently saved.
///
/// The preference being recorded always survives, even when its `savedAt` is older than every
/// other entry's (a clock that moved backwards); the least recently saved of the rest are
/// dropped, ties broken by key so the outcome never depends on dictionary order. Mirrors
/// `recordingReadingPosition`.
func recordingHideCompleted(
    savedAt: Date, forKey key: String, in entries: [String: Date], limit: Int = hideCompletedCapacity
) -> [String: Date] {
    let others = entries.filter { $0.key != key }.sorted { lhs, rhs in
        if lhs.value != rhs.value { return lhs.value > rhs.value }
        return lhs.key < rhs.key
    }
    var result: [String: Date] = [:]
    for entry in others.prefix(max(limit, 1) - 1) { result[entry.key] = entry.value }
    result[key] = savedAt
    return result
}

/// `entries` with the preference moved from `oldKey` to `newKey`: an offline-created page that
/// got its server id. An entry already under the new id wins (a resume that died mid-migration
/// let the reader toggle there); the old id's entry goes either way, since that id is dead.
func movingHideCompleted(from oldKey: String, to newKey: String, in entries: [String: Date]) -> [String: Date] {
    guard let savedAt = entries[oldKey] else { return entries }
    var result = entries
    result.removeValue(forKey: oldKey)
    if result[newKey] == nil { result[newKey] = savedAt }
    return result
}

/// A document's "Hide completed" reading preference, remembered on this device.
///
/// Only the **on** state is stored: off is the default, so "Show completed" removes the entry
/// rather than writing a false. Keyed like `ReadingPositionStore` — the signed-in account's id
/// plus `readingPositionKey(serverOrigin:documentID:)` — so one account never reads another's
/// preference and the same document id on two servers cannot collide; with no known account
/// nothing is read or saved. Capped to the `limit` most recently turned on.
///
/// Like the other stores it never throws to callers: an unreadable blob reads as empty and is
/// replaced by the next save. **Cleared on sign-out** (RootView's `onSignOut`, beside
/// `ReadingPositionStore`), **removed when a document's deletion lands**
/// (`DocumentSaveCoordinator.purgeLocalTraces`) and **moved onto the server id** when an
/// offline-created page's create syncs (the migration tails in `DocumentSaveCoordinator`).
final class HideCompletedStore {
    private static let key = "dev.llun.Schrift.hideCompleted"

    private let userDefaults: UserDefaults
    private let signedInUser: SignedInUserStore
    private let limit: Int
    private let now: () -> Date
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(
        userDefaults: UserDefaults = .standard, limit: Int = hideCompletedCapacity,
        now: @escaping () -> Date = Date.init
    ) {
        self.userDefaults = userDefaults
        self.signedInUser = SignedInUserStore(userDefaults: userDefaults)
        self.limit = limit
        self.now = now
        // Millisecond precision, like the other recency-carrying stores: whole seconds would
        // tie same-second saves and make the eviction order arbitrary.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        self.decoder = decoder
    }

    func isHidden(serverOrigin: String, documentID: UUID) -> Bool {
        guard let key = accountKey(serverOrigin: serverOrigin, documentID: documentID) else { return false }
        return loadEntries()[key] != nil
    }

    /// Remembers the preference; `false` ("Show completed") forgets it — off is the default, so
    /// nothing is stored for it.
    func setHidden(_ hidden: Bool, serverOrigin: String, documentID: UUID) {
        guard let key = accountKey(serverOrigin: serverOrigin, documentID: documentID) else { return }
        if hidden {
            saveEntries(recordingHideCompleted(savedAt: now(), forKey: key, in: loadEntries(), limit: limit))
        } else {
            remove(serverOrigin: serverOrigin, documentID: documentID)
        }
    }

    func remove(serverOrigin: String, documentID: UUID) {
        guard let key = accountKey(serverOrigin: serverOrigin, documentID: documentID) else { return }
        var entries = loadEntries()
        guard entries.removeValue(forKey: key) != nil else { return }
        saveEntries(entries)
    }

    /// Moves a preference onto the server id a synced create gave the document.
    func move(from localID: UUID, to serverID: UUID, serverOrigin: String) {
        guard let oldKey = accountKey(serverOrigin: serverOrigin, documentID: localID),
            let newKey = accountKey(serverOrigin: serverOrigin, documentID: serverID)
        else { return }
        let entries = loadEntries()
        let moved = movingHideCompleted(from: oldKey, to: newKey, in: entries)
        guard moved != entries else { return }
        saveEntries(moved)
    }

    func removeAll() {
        userDefaults.removeObject(forKey: Self.key)
    }

    private func accountKey(serverOrigin: String, documentID: UUID) -> String? {
        guard let owner = signedInUser.userID else { return nil }
        return "\(owner.uuidString.lowercased())|"
            + readingPositionKey(serverOrigin: serverOrigin, documentID: documentID)
    }

    private func loadEntries() -> [String: Date] {
        guard let data = userDefaults.data(forKey: Self.key),
            let entries = try? decoder.decode([String: Date].self, from: data)
        else { return [:] }
        return entries
    }

    private func saveEntries(_ entries: [String: Date]) {
        guard let data = try? encoder.encode(entries) else { return }
        userDefaults.set(data, forKey: Self.key)
    }
}
