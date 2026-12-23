import Foundation
import Observation
import Synchronization

/// Main-actor observable tick bumped whenever `DocumentCacheStore` or `DocumentChildrenCacheStore`
/// writes, so an open editor refreshes linked page-chip titles when another surface updates a list.
@MainActor
@Observable
final class DocumentListCacheObserver {
    static let shared = DocumentListCacheObserver()
    private(set) var revision: UInt64 = 0
    @ObservationIgnored private var writes: UInt64 = 0

    private init() {}

    nonisolated static func noteWrite() {
        if Thread.isMainThread {
            MainActor.assumeIsolated { shared.bump() }
        } else {
            Task { @MainActor in shared.bump() }
        }
    }

    /// Never reads `revision`: a view whose making writes a list would observe it from then on, and
    /// be made again by every later write.
    private func bump() {
        writes &+= 1
        revision = writes
    }
}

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
///
/// A list, its server, its account stamp and (for shared with me) the server's total are **one
/// value under one key** (`CachedList`), so no crash between writes, and no older build rewriting
/// some keys but not others, can leave one server's rows under another server's stamp.
final class DocumentCacheStore {
    private static let pinnedKey = "dev.llun.Schrift.cachedPinnedList"
    private static let recentKey = "dev.llun.Schrift.cachedRecentList"
    private static let sharedWithMeKey = "dev.llun.Schrift.cachedSharedWithMeList"
    /// One shared memo per list key (Home, Shared, the editor and the save coordinator each build
    /// a store over `.standard`), so reading all three lists never evicts one another — see `DecodedBlobMemo`.
    private static let pinnedMemo = DecodedBlobMemo<CachedList>()
    private static let recentMemo = DecodedBlobMemo<CachedList>()
    private static let sharedWithMeMemo = DecodedBlobMemo<CachedList>()
    /// Monotonic counter bumped on every write so readers can detect cached-list updates without decoding.
    private static let writeRevision = Mutex<UInt64>(0)
    static var changeRevision: UInt64 { writeRevision.withLock { $0 } }
    /// Where earlier builds kept each list as separate values (the rows under the bare key, the
    /// server under `.server`, the account under `.fetchedFor`, the shared total under
    /// `.totalCount`). Never read: they may not agree with each other, so they are dropped and
    /// the lists re-download.
    private static let legacyKeys =
        ["Pinned", "Recent", "SharedWithMe"].flatMap { name -> [String] in
            let key = "dev.llun.Schrift.cached\(name)Documents"
            return [key, key + ".server", key + ".fetchedFor"]
        } + ["dev.llun.Schrift.cachedSharedWithMeDocuments.totalCount", "dev.llun.Schrift.cachedSharedByMeDocuments"]

    /// One cached list and everything that vouches for it, written and read whole.
    private struct CachedList: Codable, Sendable {
        /// The server (`siteOrigin`) the list was fetched from.
        var server: String
        /// The account the fetch behind it was made for; nil vouches for nobody.
        var fetchedFor: UUID?
        /// The server's total for the shared-with-me list, which pages and so can hold fewer rows
        /// than there are. Saved with the list (a save without one clears it) and decremented when
        /// a row is stripped from it, so it never outlives or contradicts the rows it counts.
        var totalCount: Int?
        var documents: [Document]
    }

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
        // Drop what earlier builds left (including the removed shared-by-me list). Only write
        // when present: even removing an absent key invalidates AppStorage, which can
        // reconstruct this store and prevent the first scene from settling.
        for key in Self.legacyKeys where userDefaults.object(forKey: key) != nil {
            userDefaults.removeObject(forKey: key)
        }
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
        save(documents, forKey: Self.sharedWithMeKey, fetchedFor: ownerUserID, totalCount: totalCount)
    }

    /// The server's total last saved with the shared-with-me list, or nil when none was.
    func loadSharedWithMeTotalCount() -> Int? {
        list(forKey: Self.sharedWithMeKey)?.totalCount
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
            guard let list = list(forKey: key), list.fetchedFor == ownerUserID else { return [] }
            return list.documents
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
            guard var list = list(forKey: key), list.documents.contains(where: { $0.id == documentID }) else {
                continue
            }
            list.documents.removeAll { $0.id == documentID }
            list.totalCount = list.totalCount.map { max($0 - 1, 0) }
            write(list, forKey: key)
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
        guard var list = list(forKey: Self.recentKey), list.documents.contains(where: { $0.id == documentID })
        else { return }
        list.documents.removeAll { $0.id == documentID }
        write(list, forKey: Self.recentKey)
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
        guard var list = list(forKey: Self.recentKey), !list.documents.contains(where: { $0.id == document.id })
        else { return }
        list.documents.insert(document, at: 0)
        list.fetchedFor = nil
        write(list, forKey: Self.recentKey)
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
            guard var list = list(forKey: key), list.documents.contains(where: { $0.id == documentID }) else {
                continue
            }
            list.documents = applyingFavoriteFlag(list.documents, documentID: documentID, isFavorite: isFavorite)
            write(list, forKey: key)
        }

        // …and membership of the pinned list.
        guard var pinned = list(forKey: Self.pinnedKey) else { return }
        let alreadyPinned = pinned.documents.contains { $0.id == documentID }
        if isFavorite {
            guard !alreadyPinned, var copy = document else { return }
            copy.isFavorite = true
            pinned.documents.insert(copy, at: 0)
            // An inserted row clears the account stamp, for the reason `insertRecentDocument` gives.
            pinned.fetchedFor = nil
        } else {
            guard alreadyPinned else { return }
            pinned.documents.removeAll { $0.id == documentID }
        }
        write(pinned, forKey: Self.pinnedKey)
    }

    private static func memo(forKey key: String) -> DecodedBlobMemo<CachedList> {
        switch key {
        case pinnedKey: return pinnedMemo
        case recentKey: return recentMemo
        default: return sharedWithMeMemo
        }
    }

    /// The list under `key` with its stamps, or nil when it was never cached for this server.
    private func list(forKey key: String) -> CachedList? {
        guard !serverOrigin.isEmpty, let data = userDefaults.data(forKey: key),
            let list = Self.memo(forKey: key).value(
                for: data, decode: { try? decoder.decode(CachedList.self, from: $0) }),
            list.server == serverOrigin
        else {
            return nil
        }
        return list
    }

    private func load(forKey key: String) -> [Document]? {
        list(forKey: key)?.documents
    }

    private func owner(forKey key: String) -> UUID? {
        list(forKey: key)?.fetchedFor
    }

    /// Writes a whole list for this server, replacing its account stamp and total.
    private func save(
        _ documents: [Document], forKey key: String, fetchedFor ownerUserID: UUID?, totalCount: Int? = nil
    ) {
        write(
            CachedList(server: serverOrigin, fetchedFor: ownerUserID, totalCount: totalCount, documents: documents),
            forKey: key)
    }

    /// The one write every list goes through: the rows and everything vouching for them together.
    /// Edits rewrite a list `list(forKey:)` returned, so its stamps are this server's and are kept.
    private func write(_ list: CachedList, forKey key: String) {
        guard !serverOrigin.isEmpty, let data = try? encoder.encode(list) else { return }
        userDefaults.set(data, forKey: key)
        Self.writeRevision.withLock { $0 &+= 1 }
        DocumentListCacheObserver.noteWrite()
    }
}
