import Foundation
import Synchronization

/// One document's cached children list (sub pages), keyed externally by the
/// parent's UUID. `syncedAt` is the wall-clock of the fetch that produced it
/// and drives eviction recency.
struct CachedChildrenEntry: Codable, Equatable, Sendable {
    var documents: [Document]
    var syncedAt: Date
}

/// UserDefaults-backed cache of children lists keyed by parent document.
/// These are list metadata (titles, dates, abilities) — small enough for
/// UserDefaults, unlike the full bodies `DocumentContentCacheStore` keeps on
/// disk. Capped to the `limit` parents with the newest `syncedAt`, selected
/// by the same pure `contentCacheEvictions` function the content cache uses.
/// Like the other stores it never throws; `children(for:)` returns nil when a
/// parent was never cached — distinct from a cached empty list, which is a
/// real fetch result.
///
/// A store is bound to one server (`serverOrigin`, as `DocumentContentCacheStore` is) and keeps
/// that server's lists in a blob of their own, capped on its own: a page id is a page only on its
/// own server, so the same parent id on two servers is never shown, edited or purged from the
/// other. Only the server in use keeps its lists, as Home's lists do: a store's first write drops
/// every other server's blob. With no server known it reads and writes nothing.
final class DocumentChildrenCacheStore {
    /// The one blob every server shared before lists were kept per server. Its lists name no
    /// server, so it is dropped (they re-download); never read.
    private static let unscopedKey = "dev.llun.Schrift.cachedDocumentChildren"
    /// Shared by every instance (the save coordinator, the editor and the Pages drawer each
    /// build one over `.standard`): it memoizes the decode of whatever bytes were last read, so
    /// a write by any of them is seen by all — see `DecodedBlobMemo`.
    private static let memo = DecodedBlobMemo<[UUID: CachedChildrenEntry]>()
    /// Monotonic counter bumped on every write or wipe so readers can detect children-list updates.
    private static let writeRevision = Mutex<UInt64>(0)
    static var changeRevision: UInt64 { writeRevision.withLock { $0 } }

    private let userDefaults: UserDefaults
    /// The server this store reads and writes for (`siteOrigin`, the same value as `client.serverOrigin`).
    let serverOrigin: String
    /// This server's blob: the unscoped key plus the server, so no two servers share one.
    private var key: String { Self.unscopedKey + "|" + serverOrigin }
    private let limit: Int
    private let now: () -> Date
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder
    /// Whether this store has dropped the other servers' blobs, which its first write does.
    private var droppedOtherServers = false

    init(
        userDefaults: UserDefaults = .standard, serverOrigin: String, limit: Int = 100,
        now: @escaping () -> Date = Date.init
    ) {
        self.userDefaults = userDefaults
        self.serverOrigin = serverOrigin
        self.limit = limit
        self.now = now
        // Millisecond precision, matching PendingDraftStore: plain .iso8601
        // truncates to whole seconds, which would make same-second saves tie
        // on `syncedAt` and turn eviction recency arbitrary.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        self.decoder = decoder
        // Only when present: removing an absent key still invalidates AppStorage (see
        // docs/standards/persistence.md, startup store reconstruction).
        if !serverOrigin.isEmpty, userDefaults.object(forKey: Self.unscopedKey) != nil {
            userDefaults.removeObject(forKey: Self.unscopedKey)
        }
    }

    func children(for parentID: UUID) -> [Document]? {
        loadEntries()[parentID]?.documents
    }

    func document(for documentID: UUID) -> Document? {
        loadEntries().values.flatMap(\.documents).first { $0.id == documentID }
    }

    /// The cached children of the given parents only, the most recently synced list first. A
    /// document listed under two of them appears twice; callers de-duplicate.
    ///
    /// Deliberately not "every cached list": this store is not account-scoped and survives
    /// sign-out, so only a caller that can vouch for each parent (the editor's `[[` page picker
    /// passes the open document and the pages this account is known to see) may read its children.
    func children(ofParents parentIDs: Set<UUID>) -> [Document] {
        loadEntries().filter { parentIDs.contains($0.key) }.values
            .sorted { $0.syncedAt > $1.syncedAt }
            .flatMap(\.documents)
    }

    func save(_ documents: [Document], for parentID: UUID) {
        var entries = loadEntries()
        entries[parentID] = CachedChildrenEntry(documents: documents, syncedAt: now())
        let index = entries.map { ContentCacheIndexEntry(id: $0.key, syncedAt: $0.value.syncedAt) }
        for evicted in contentCacheEvictions(index: index, limit: limit) {
            entries.removeValue(forKey: evicted)
        }
        saveEntries(entries)
    }

    func remove(parentID: UUID) {
        var entries = loadEntries()
        guard entries.removeValue(forKey: parentID) != nil else { return }
        saveEntries(entries)
    }

    /// Strips a deleted/revoked document out of every parent's cached list.
    /// `remove(parentID:)` alone would leave the document as a ghost child of
    /// its parent (and of any other cached list containing it) until the next
    /// successful revalidation — which offline never comes.
    func removeDocument(_ documentID: UUID) {
        var entries = loadEntries()
        var changed = false
        for (parentID, entry) in entries where entry.documents.contains(where: { $0.id == documentID }) {
            var updated = entry
            updated.documents.removeAll { $0.id == documentID }
            entries[parentID] = updated
            changed = true
        }
        guard changed else { return }
        saveEntries(entries)
    }

    func removeAll() {
        guard !serverOrigin.isEmpty else { return }
        userDefaults.removeObject(forKey: key)
        Self.writeRevision.withLock { $0 &+= 1 }
        DocumentListCacheObserver.noteWrite()
    }

    private func loadEntries() -> [UUID: CachedChildrenEntry] {
        guard !serverOrigin.isEmpty, let data = userDefaults.data(forKey: key), let entries = decoded(data) else {
            return [:]
        }
        return entries
    }

    /// The blob's decode, memoized on its bytes: a read with no write since the last one costs a
    /// byte comparison, not a decode of every cached list. nil means undecodable, exactly as the
    /// direct `try? decode` it replaces.
    private func decoded(_ data: Data) -> [UUID: CachedChildrenEntry]? {
        Self.memo.value(for: data) { try? decoder.decode([UUID: CachedChildrenEntry].self, from: $0) }
    }

    private func saveEntries(_ entries: [UUID: CachedChildrenEntry]) {
        guard !serverOrigin.isEmpty, let data = try? encoder.encode(entries) else { return }
        if !droppedOtherServers {
            droppedOtherServers = true
            let prefix = Self.unscopedKey + "|"
            for other in userDefaults.dictionaryRepresentation().keys where other.hasPrefix(prefix) && other != key {
                userDefaults.removeObject(forKey: other)
            }
        }
        userDefaults.set(data, forKey: key)
        Self.writeRevision.withLock { $0 &+= 1 }
        DocumentListCacheObserver.noteWrite()
    }
}
