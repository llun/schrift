import Foundation

/// Cached document-list metadata (titles, dates, abilities — never content).
/// The Optional loads return nil when a list was never cached, which is
/// distinct from a cached empty list (a real fetch result): the nil case is
/// what allows the UI to show its one first-run spinner.
///
/// **The lists are not cleared on sign-out** (a recorded decision), so after an account switch
/// they can hold the previous account's rows until the next successful fetch. Each list
/// therefore also records **whose fetch wrote it** — the signed-in user id the list load ran
/// under — and `documents(fetchedFor:)` answers only the lists written for that account.
/// Home itself still renders whatever is cached; the stamp is for readers that must not show
/// one account's titles to another, such as the editor's `[[` page picker.
///
/// Each list also records **the server it was fetched from**, and a store is bound to one server
/// (`serverOrigin`, as `DocumentContentCacheStore` is): a list from another server, or one written
/// before lists recorded a server, reads as never cached, is left alone by every edit, and is
/// replaced by this server's next fetch. With no server known it reads and writes nothing.
final class DocumentCacheStore {
    private static let pinnedKey = "dev.llun.Schrift.cachedPinnedDocuments"
    private static let recentKey = "dev.llun.Schrift.cachedRecentDocuments"
    private static let sharedWithMeKey = "dev.llun.Schrift.cachedSharedWithMeDocuments"
    /// The account each list was last fetched for, as a user-id string, stored under the
    /// list's own key plus this suffix. Absent means unknown, which vouches for nobody.
    private static let ownerSuffix = ".fetchedFor"
    /// The server (`siteOrigin`) each list was fetched from, under the list's key plus this suffix.
    private static let serverSuffix = ".server"
    /// The server's total for the shared-with-me list, which pages and so can hold fewer rows
    /// than there are. Written with the list (a save without one clears it) and decremented when
    /// a row is stripped from it, so it never outlives or contradicts the rows it counts.
    private static let sharedWithMeTotalKey = sharedWithMeKey + ".totalCount"

    let userDefaults: UserDefaults
    /// The server this store reads and writes for (`siteOrigin`, the same value as `client.serverOrigin`).
    let serverOrigin: String
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    init(userDefaults: UserDefaults = .standard, serverOrigin: String) {
        self.userDefaults = userDefaults
        self.serverOrigin = serverOrigin
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        self.decoder = decoder
        // The shared-by-me list was removed; drop any entry a previous app
        // version left stranded so it doesn't linger unread in UserDefaults. Only write
        // when migration is needed: even removing an absent key invalidates AppStorage,
        // which can reconstruct this store and prevent the first scene from settling.
        let legacyKey = "dev.llun.Schrift.cachedSharedByMeDocuments"
        if userDefaults.object(forKey: legacyKey) != nil { userDefaults.removeObject(forKey: legacyKey) }
    }

    func loadPinnedDocuments() -> [Document] {
        load(forKey: Self.pinnedKey) ?? []
    }

    func loadRecentDocuments() -> [Document]? {
        load(forKey: Self.recentKey)
    }

    func loadSharedWithMeDocuments() -> [Document]? {
        load(forKey: Self.sharedWithMeKey)
    }

    /// Writes a whole list. `ownerUserID` is the account the fetch behind it was made for. A
    /// save without one (the account is unknown, or the list was rebuilt locally) **clears**
    /// the stamp, so a list never stays vouched for by an account whose rows it may not hold.
    func savePinnedDocuments(_ documents: [Document], fetchedFor ownerUserID: UUID? = nil) {
        save(documents, forKey: Self.pinnedKey, fetchedFor: ownerUserID)
    }

    func saveRecentDocuments(_ documents: [Document], fetchedFor ownerUserID: UUID? = nil) {
        save(documents, forKey: Self.recentKey, fetchedFor: ownerUserID)
    }

    func saveSharedWithMeDocuments(
        _ documents: [Document], totalCount: Int? = nil, fetchedFor ownerUserID: UUID? = nil
    ) {
        guard !serverOrigin.isEmpty else { return }
        save(documents, forKey: Self.sharedWithMeKey, fetchedFor: ownerUserID)
        if let totalCount {
            userDefaults.set(totalCount, forKey: Self.sharedWithMeTotalKey)
        } else if userDefaults.object(forKey: Self.sharedWithMeTotalKey) != nil {
            userDefaults.removeObject(forKey: Self.sharedWithMeTotalKey)
        }
    }

    /// The server's total last saved with the shared-with-me list, or nil when none was.
    func loadSharedWithMeTotalCount() -> Int? {
        guard isThisServers(Self.sharedWithMeKey) else { return nil }
        return userDefaults.object(forKey: Self.sharedWithMeTotalKey) as? Int
    }

    /// The account whose fetch last wrote the recents list, or nil when unknown. A list loaded
    /// beyond its first page keeps those rows across a re-check only for that same account.
    func recentDocumentsOwner() -> UUID? {
        owner(forKey: Self.recentKey)
    }

    func sharedWithMeDocumentsOwner() -> UUID? {
        owner(forKey: Self.sharedWithMeKey)
    }

    /// Every cached list that a fetch for `ownerUserID` wrote — recents, then pinned, then
    /// shared with me — skipping any list written for another account or an unknown one. A
    /// document in more than one list appears more than once; callers de-duplicate.
    func documents(fetchedFor ownerUserID: UUID) -> [Document] {
        [Self.recentKey, Self.pinnedKey, Self.sharedWithMeKey].flatMap { key -> [Document] in
            guard owner(forKey: key) == ownerUserID else { return [] }
            return load(forKey: key) ?? []
        }
    }

    func document(for documentID: UUID) -> Document? {
        (loadPinnedDocuments() + (loadRecentDocuments() ?? []) + (loadSharedWithMeDocuments() ?? []))
            .first { $0.id == documentID }
    }

    /// Strip a document from every cached list — what a landed deletion owes the lists that
    /// were showing it. Without it the row survives until the next *successful* fetch, which
    /// is exactly what a deletion queued offline does not have.
    ///
    /// **Never fabricates.** A list that was never cached stays never-cached: nil and `[]` are
    /// read as different everywhere (nil is what lets a screen show its one first-run
    /// placeholder), so writing an empty array here would tell Home it had fetched and found
    /// nothing. Only a list that actually holds the document is rewritten, so this is also a
    /// no-op for the common case.
    func removeDocument(_ documentID: UUID) {
        for key in [Self.pinnedKey, Self.recentKey, Self.sharedWithMeKey] {
            guard let documents = load(forKey: key), documents.contains(where: { $0.id == documentID }) else {
                continue
            }
            save(documents.filter { $0.id != documentID }, forKey: key)
            if key == Self.sharedWithMeKey, let total = loadSharedWithMeTotalCount() {
                userDefaults.set(max(total - 1, 0), forKey: Self.sharedWithMeTotalKey)
            }
        }
    }

    /// Strip a document from the **recents** list alone — what a document that has just been
    /// filed under a parent owes Home's top-level feed.
    ///
    /// Deliberately not `removeDocument`, which would take the pinned and shared entries with
    /// it. Neither is a fact about placement: a favorite is a per-user annotation the server
    /// keeps across a move, and shared-with-me membership is decided by access, which a move
    /// does not change. Removing either would hide a document the next fetch puts straight
    /// back, and an offline relaunch would show neither.
    ///
    /// **Never fabricates**, for the same reason as its neighbours.
    func removeRecentDocument(_ documentID: UUID) {
        guard let documents = load(forKey: Self.recentKey), documents.contains(where: { $0.id == documentID })
        else { return }
        save(documents.filter { $0.id != documentID }, forKey: Self.recentKey)
    }

    /// Put a document at the top of the cached recents list — what a promotion to the top level
    /// owes a Home that may not fetch again before the next launch.
    ///
    /// **Never fabricates**, so a device whose recents were never cached stays never-cached and
    /// keeps its first-run placeholder, exactly as `insertIntoListCaches` refuses to.
    ///
    /// The list's account stamp is cleared. This store cannot tell whose row is being added,
    /// and a list that may now mix two accounts' rows must vouch for neither until the next
    /// fetch rewrites it.
    func insertRecentDocument(_ document: Document) {
        guard var recents = load(forKey: Self.recentKey), !recents.contains(where: { $0.id == document.id })
        else { return }
        recents.insert(document, at: 0)
        save(recents, forKey: Self.recentKey, fetchedFor: nil)
    }

    /// Reflect a pin/unpin in every cached list, so a relaunch — or an offline launch, which
    /// has nothing else to go on — does not show the pre-pin answer until the next successful
    /// fetch.
    ///
    /// **Never fabricates**, for exactly the reason `removeDocument` does not: nil and `[]`
    /// are read as different everywhere, and writing an empty recents array here would tell
    /// Home it had fetched and found nothing, suppressing its first-run placeholder. The
    /// pinned key is the one safe exception and only when it already exists —
    /// `loadPinnedDocuments` collapses nil to `[]`, so it has no never-cached state to
    /// destroy, but staying consistent with the others costs nothing.
    ///
    /// `document` is the row to insert when pinning something the cached pinned list does not
    /// yet hold; unpinning ignores it.
    func setFavorite(_ documentID: UUID, isFavorite: Bool, document: Document?) {
        // The flag, wherever the document appears.
        for key in [Self.recentKey, Self.sharedWithMeKey] {
            guard let documents = load(forKey: key), documents.contains(where: { $0.id == documentID }) else {
                continue
            }
            save(
                applyingFavoriteFlag(documents, documentID: documentID, isFavorite: isFavorite),
                forKey: key)
        }

        // …and membership of the pinned list.
        guard var pinned = load(forKey: Self.pinnedKey) else { return }
        let alreadyPinned = pinned.contains { $0.id == documentID }
        if isFavorite {
            guard !alreadyPinned, var copy = document else { return }
            copy.isFavorite = true
            pinned.insert(copy, at: 0)
            // An inserted row clears the account stamp, for the reason `insertRecentDocument` gives.
            save(pinned, forKey: Self.pinnedKey, fetchedFor: nil)
        } else {
            guard alreadyPinned else { return }
            pinned.removeAll { $0.id == documentID }
            save(pinned, forKey: Self.pinnedKey)
        }
    }

    /// Whether the list under `key` was written for the server this store is bound to.
    private func isThisServers(_ key: String) -> Bool {
        !serverOrigin.isEmpty && userDefaults.string(forKey: key + Self.serverSuffix) == serverOrigin
    }

    /// The list under `key`, or nil when it was never cached for this server.
    private func load(forKey key: String) -> [Document]? {
        guard isThisServers(key), let data = userDefaults.data(forKey: key),
            let documents = try? decoder.decode([Document].self, from: data)
        else {
            return nil
        }
        return documents
    }

    /// Rewrites a list and keeps its account and server stamps: for edits that only remove rows or
    /// flip a flag, which cannot add another account's documents to it. Only ever called on a list
    /// `load` returned, so the list is already this server's.
    private func save(_ documents: [Document], forKey key: String) {
        guard let data = try? encoder.encode(documents) else { return }
        userDefaults.set(data, forKey: key)
    }

    /// Writes a list for this server and replaces its account stamp, removing it when `ownerUserID`
    /// is nil.
    private func save(_ documents: [Document], forKey key: String, fetchedFor ownerUserID: UUID?) {
        guard !serverOrigin.isEmpty, let data = try? encoder.encode(documents) else { return }
        userDefaults.set(data, forKey: key)
        userDefaults.set(serverOrigin, forKey: key + Self.serverSuffix)
        if let ownerUserID {
            userDefaults.set(ownerUserID.uuidString, forKey: key + Self.ownerSuffix)
        } else if userDefaults.object(forKey: key + Self.ownerSuffix) != nil {
            userDefaults.removeObject(forKey: key + Self.ownerSuffix)
        }
    }

    private func owner(forKey key: String) -> UUID? {
        guard isThisServers(key) else { return nil }
        return userDefaults.string(forKey: key + Self.ownerSuffix).flatMap(UUID.init(uuidString:))
    }
}
