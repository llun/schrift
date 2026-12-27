import Foundation
import Synchronization

/// One row of the content-cache eviction index. Kept `Equatable` so the
/// selection logic below is a top-level pure function testable without the
/// filesystem (mirroring `addingRecentServer`/`addingRecentSearch`).
public struct ContentCacheIndexEntry: Equatable {
    public let id: UUID
    public let syncedAt: Date

    public init(id: UUID, syncedAt: Date) {
        self.id = id
        self.syncedAt = syncedAt
    }
}

/// IDs to evict so that only the `limit` most-recently-synced entries remain,
/// ordered most-recently-evictable first (i.e. newest of the evicted first).
public func contentCacheEvictions(index: [ContentCacheIndexEntry], limit: Int) -> [UUID] {
    guard index.count > limit else { return [] }
    return
        index
        .sorted { $0.syncedAt > $1.syncedAt }
        .dropFirst(limit)
        .map(\.id)
}

/// A previously-synced copy of a document's content. `syncedAt` is the client
/// wall-clock of the successful fetch/save that produced it (used only for
/// eviction ordering, never for freshness).
///
/// `serverUpdatedAt` is the server's own `updated_at` when this copy came from a
/// fetch, and nil when it came from a void save (the save PATCHes return no
/// timestamp). It exists so a cache-derived draft baseline can compare
/// server-clock-to-server-clock — the original "no server timestamp" objection
/// was about mixing the client and server clocks, which a server-clock-only
/// comparison does not do; nil truthfully means "unknown after a void save" and
/// the entry's `markdown` still anchors a content comparison. It is Optional, so
/// entries written before the field existed decode as nil.
public struct CachedDocumentContent: Codable, Equatable, Sendable {
    public let documentID: UUID
    public let title: String?
    public let markdown: String
    public let syncedAt: Date
    public let serverUpdatedAt: Date?

    public init(
        documentID: UUID,
        title: String?,
        markdown: String,
        syncedAt: Date,
        serverUpdatedAt: Date? = nil
    ) {
        self.documentID = documentID
        self.title = title
        self.markdown = markdown
        self.syncedAt = syncedAt
        self.serverUpdatedAt = serverUpdatedAt
    }
}

/// On-disk cache of document content: one JSON file per document under
/// Application Support (durable — "keep local" means it survives; Caches
/// would be OS-reclaimable). Stateless: the eviction index is derived from
/// disk on every call, so independently constructed instances over the same
/// directory stay consistent. Like the other stores it never throws and is
/// confined to `@MainActor` callers (the closure `allContentsReader()` returns is
/// the one piece meant to run elsewhere). Entries hold full user document text —
/// never log or print their contents.
///
/// One folder per account under `root`, and in it one per server (`serverOrigin`, which the store
/// is bound to like `PendingDraftStore`): a page id is a page only on its own server, so another
/// server's body for the same id is never shown. The account is resolved on every call from
/// `SignedInUserStore`, so a store built before an account change reads the new account's folder
/// and never the old one's, and nothing is wiped when the account changes. With no account or no
/// server known it reads and writes nothing. `directory` pins a single folder instead (tests).
public final class DocumentContentCacheStore {
    public static let defaultRoot = FileManager.default
        .urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("dev.llun.Schrift/ContentCache", isDirectory: true)
    private static let accountFoldersKey = "dev.llun.Schrift.contentCache.accountFolders"
    private static let serverFoldersKey = "dev.llun.Schrift.contentCache.serverFolders"

    private let pinnedDirectory: URL?
    private let root: URL
    /// The server this store reads and writes for (`siteOrigin`).
    public let serverOrigin: String?
    private let signedInUser: SignedInUserStore
    private let userDefaults: UserDefaults
    private let fileManager: FileManager
    private let limit: Int
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    /// The store production builds. `serverOrigin` has no default, so a forgotten server is a
    /// compile error; nil (or empty) binds no server, as the sign-out wipe and the launch moves do.
    convenience public init(
        root: URL = DocumentContentCacheStore.defaultRoot, serverOrigin: String?,
        userDefaults: UserDefaults = .standard, fileManager: FileManager = .default, limit: Int = 50
    ) {
        self.init(
            pinnedDirectory: nil, root: root, serverOrigin: serverOrigin, userDefaults: userDefaults,
            fileManager: fileManager, limit: limit)
    }

    /// A store pinned to one folder, whatever account or server is in front (tests and UI test hosts).
    convenience public init(directory: URL, fileManager: FileManager = .default, limit: Int = 50) {
        self.init(
            pinnedDirectory: directory, root: Self.defaultRoot, serverOrigin: nil, userDefaults: .standard,
            fileManager: fileManager, limit: limit)
    }

    private init(
        pinnedDirectory: URL?, root: URL, serverOrigin: String?, userDefaults: UserDefaults,
        fileManager: FileManager, limit: Int
    ) {
        self.fileManager = fileManager
        self.pinnedDirectory = pinnedDirectory
        self.root = root
        self.serverOrigin = serverOrigin
        self.signedInUser = SignedInUserStore(userDefaults: userDefaults)
        self.userDefaults = userDefaults
        self.limit = limit
        // Millisecond precision, matching PendingDraftStore: plain .iso8601
        // truncates to whole seconds.
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        self.encoder = encoder
        self.decoder = Self.makeDecoder()
    }

    private static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }

    /// Run once, at launch before any sign-in can name an account: bodies an earlier build kept
    /// in the flat `root` move into the account signed in at that moment. With none known they are
    /// deleted — a re-downloadable cache, not unsent work. The flag is set only once `root` was
    /// listed (or is missing) and every file moved or deleted, so a failure retries at the next
    /// launch. Files an older build writes there later are never read, and go with the sign-out
    /// wipe of `root`.
    public static func moveEarlierBodiesIntoAccountFolder(
        root: URL = defaultRoot, userDefaults: UserDefaults = .standard, fileManager: FileManager = .default
    ) {
        guard !userDefaults.bool(forKey: accountFoldersKey) else { return }
        let store = DocumentContentCacheStore(
            root: root, serverOrigin: nil, userDefaults: userDefaults, fileManager: fileManager)
        let account = store.signedInUser.userID.map { Self.accountFolder(root: root, owner: $0) }
        var succeeded = true
        var files: [URL] = []
        if fileManager.fileExists(atPath: root.path) {
            do {
                files = try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            } catch {
                succeeded = false
            }
        }
        for file in files where file.pathExtension == "json" {
            if let account {
                succeeded = store.place(file, in: account) && succeeded
            } else {
                succeeded = (try? fileManager.removeItem(at: file)) != nil && succeeded
            }
        }
        if succeeded { userDefaults.set(true, forKey: accountFoldersKey) }
    }

    /// Run at launch after `moveEarlierBodiesIntoAccountFolder` and the drafts' server
    /// assignment, before any sign-in, until one run succeeds: bodies from before servers were
    /// recorded sit loose in their account's folder. Each goes to the server its account's own
    /// unsent work on that page names (`UnsentWork.server`). The rest are deleted to re-download —
    /// except a body unsent work still names (or might: a pending store or replica that does not
    /// read), which stays where it is, shown nowhere but kept, until a sign-in files it
    /// (`fileLooseBodies`). The flag is set only once every file was read and moved, deleted or
    /// kept because readable unsent work names it, so a failure, or a body kept while some unsent
    /// work does not read, retries at the next launch; a body already moved is not seen again.
    /// shortcut: a pending store whose data was set aside as unreadable stays unknown for good, so
    /// with any loose body left the move then reruns at every launch; record retryable evidence
    /// apart if that cost shows.
    public static func moveEarlierBodiesIntoServerFolders(
        root: URL = defaultRoot, userDefaults: UserDefaults = .standard, fileManager: FileManager = .default,
        replicaStore: ReplicaStore? = nil
    ) {
        guard !userDefaults.bool(forKey: serverFoldersKey) else { return }
        let store = DocumentContentCacheStore(
            root: root, serverOrigin: nil, userDefaults: userDefaults, fileManager: fileManager)
        var succeeded = true
        var accounts: [URL] = []
        if fileManager.fileExists(atPath: root.path) {
            do {
                accounts = try fileManager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            } catch {
                succeeded = false
            }
        }
        var work: UnsentWork?
        for account in accounts {
            guard let owner = UUID(uuidString: account.lastPathComponent) else { continue }
            guard let loose = store.looseBodies(of: owner) else {
                succeeded = false
                continue
            }
            for (file, documentID) in loose {
                let unsent =
                    work ?? UnsentWork(userDefaults: userDefaults, replicaStore: replicaStore ?? ReplicaStore())
                work = unsent
                if let folder = unsent.server(owner: owner, documentID: documentID).flatMap({
                    Self.folder(root: root, owner: owner, server: $0)
                }) {
                    succeeded = store.place(file, in: folder) && succeeded
                } else if !unsent.names(documentID) {
                    succeeded = (try? fileManager.removeItem(at: file)) != nil && succeeded
                } else if unsent.isUnknown {
                    // Kept on evidence that does not read: retry once it does.
                    succeeded = false
                }
            }
        }
        if succeeded { userDefaults.set(true, forKey: serverFoldersKey) }
    }

    /// `owner` was just named by this store's server (beside each
    /// `PendingDraftStore.assignServerToDraftsOf`): its bodies the launch left loose go to this
    /// server's folder when its unsent work on that page now names this server. Nothing else
    /// moves. Where this server already caches the page, the copy written later is kept
    /// (`place`): the loose one goes, or it replaces the server folder's older copy — only a
    /// re-downloadable cached copy is ever deleted.
    public func fileLooseBodies(of owner: UUID, replicaStore: ReplicaStore? = nil) {
        guard pinnedDirectory == nil, let serverOrigin,
            let folder = Self.folder(root: root, owner: owner, server: serverOrigin),
            let loose = looseBodies(of: owner), !loose.isEmpty
        else { return }
        let work = UnsentWork(userDefaults: userDefaults, replicaStore: replicaStore ?? ReplicaStore())
        for (file, documentID) in loose where work.server(owner: owner, documentID: documentID) == serverOrigin {
            _ = place(file, in: folder)
        }
    }

    /// The bodies loose in `owner`'s folder (cached before servers were recorded), or nil when
    /// the folder exists but cannot be listed.
    private func looseBodies(of owner: UUID) -> [(file: URL, documentID: UUID)]? {
        let account = Self.accountFolder(root: root, owner: owner)
        guard fileManager.fileExists(atPath: account.path) else { return [] }
        guard let files = try? fileManager.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)
        else { return nil }
        return files.compactMap { file in
            guard file.pathExtension == "json",
                let documentID = UUID(uuidString: file.deletingPathExtension().lastPathComponent)
            else { return nil }
            return (file, documentID)
        }
    }

    /// Moves a loose body into `folder`. When the folder already holds the page, the copy written
    /// later stays and the other goes: after a downgrade and re-upgrade the loose one can be newer.
    private func place(_ file: URL, in folder: URL) -> Bool {
        ensureDirectory(folder)
        let destination = folder.appendingPathComponent(file.lastPathComponent)
        if fileManager.fileExists(atPath: destination.path) {
            guard let loose = modificationDate(of: file), let kept = modificationDate(of: destination), loose > kept
            else { return (try? fileManager.removeItem(at: file)) != nil }
            // A failed move after this removal leaves the loose copy for the retry.
            guard (try? fileManager.removeItem(at: destination)) != nil else { return false }
        }
        return (try? fileManager.moveItem(at: file, to: destination)) != nil
    }

    private func modificationDate(of file: URL) -> Date? {
        (try? fileManager.attributesOfItem(atPath: file.path))?[.modificationDate] as? Date
    }

    /// Unsent work on the device that names a page, and the server it was recorded for: drafts,
    /// queued deletions, creates, photos and native replicas with unsent edits.
    private struct UnsentWork {
        private struct Page: Hashable {
            public let owner: UUID
            public let documentID: UUID
        }

        /// Each page's server, and the pages two servers' records name.
        private struct Servers {
            private var known: [Page: String] = [:]
            private var ambiguous: Set<Page> = []

            mutating func note(_ page: Page, _ server: String) {
                if let earlier = known[page], earlier != server { ambiguous.insert(page) }
                known[page] = server
            }

            func names(_ page: Page) -> Bool { known[page] != nil }
            public func server(of page: Page) -> String? { ambiguous.contains(page) ? nil : known[page] }
        }

        private var servers = Servers()
        /// Queued deletions alone: their undo revives the page from its body on their server.
        private var deletions = Servers()
        private var documents: Set<UUID> = []
        /// A pending store holds data that does not decode, or a replica folder does not list or read.
        private(set) var isUnknown = false

        init(userDefaults: UserDefaults, replicaStore: ReplicaStore) {
            let drafts = PendingDraftStore(userDefaults: userDefaults)
            let deletes = PendingDocumentDeleteStore(userDefaults: userDefaults)
            let creates = PendingDocumentCreateStore(userDefaults: userDefaults)
            let photos = PendingAttachmentStore(userDefaults: userDefaults)
            let replicas = replicaStore.unsentScopes()
            isUnknown =
                drafts.holdsUnreadableData || deletes.holdsUnreadableData || creates.holdsUnreadableData
                || photos.holdsUnreadableData || replicas == nil
            for draft in drafts.allDraftsOfEveryAccount() {
                note(draft.documentID, owner: draft.owner, server: draft.server)
            }
            for delete in deletes.allDeletes() {
                note(delete.documentID, owner: delete.ownerUserID, server: delete.serverOrigin)
                if let owner = delete.ownerUserID, !delete.serverOrigin.isEmpty {
                    deletions.note(Page(owner: owner, documentID: delete.documentID), delete.serverOrigin)
                }
            }
            for create in creates.allCreates() {
                note(create.localID, owner: create.ownerUserID, server: create.serverOrigin)
                if let posted = create.syncedServerID {
                    note(posted, owner: create.ownerUserID, server: create.serverOrigin)
                }
            }
            for photo in photos.allAttachments() {
                note(photo.documentID, owner: photo.ownerUserID, server: photo.serverOrigin)
            }
            for scope in replicas ?? [] {
                note(scope.documentID, owner: scope.ownerUserID, server: scope.serverOrigin)
            }
        }

        private mutating func note(_ documentID: UUID, owner: UUID?, server: String?) {
            documents.insert(documentID)
            guard let owner, let server, !server.isEmpty else { return }
            servers.note(Page(owner: owner, documentID: documentID), server)
        }

        /// The server `owner`'s unsent work on the page names: a queued deletion's when one names
        /// it (other work holds its own content), else the one all its work names. nil when two
        /// servers' records disagree, or none names a server.
        public func server(owner: UUID, documentID: UUID) -> String? {
            let page = Page(owner: owner, documentID: documentID)
            return deletions.names(page) ? deletions.server(of: page) : servers.server(of: page)
        }

        func names(_ documentID: UUID) -> Bool { isUnknown || documents.contains(documentID) }
    }

    public func content(for documentID: UUID) -> CachedDocumentContent? {
        guard let url = fileURL(for: documentID), let data = try? Data(contentsOf: url) else { return nil }
        return try? decoder.decode(CachedDocumentContent.self, from: data)
    }

    /// Whether `content(for:)` has a body to read, without reading it: a list asks for every row.
    public func hasContent(for documentID: UUID) -> Bool {
        fileURL(for: documentID).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
    }

    /// `session` is the sign-in the body was fetched or saved under: a response that lands after
    /// another account (or no known account) took over is written nowhere, so it can never reach
    /// another account's folder; the same account signing in again keeps receiving its own.
    public func save(_ entry: CachedDocumentContent, during session: SignedInSession? = nil) {
        if let session, pinnedDirectory == nil, !session.isStill(signedInUser.session) { return }
        guard let directory, let data = try? encoder.encode(entry) else { return }
        ensureDirectory(directory)
        try? data.write(to: Self.fileURL(for: entry.documentID, in: directory), options: .atomic)
        evictBeyondLimit(in: directory)
    }

    /// Every entry on disk, in no particular order. A file that no longer
    /// decodes is skipped rather than failing the whole listing, the same
    /// answer `content(for:)` gives for it.
    func allContents() -> [CachedDocumentContent] {
        guard let directory else { return [] }
        return Self.readAllContents(in: directory, fileManager: fileManager, decoder: decoder)
    }

    /// `allContents()` as a closure that may run on any thread, for a caller that
    /// must keep the whole-directory read and decode — `limit` files, or every downloaded page — off
    /// the main actor (the Attachments list). It captures only the directory, which
    /// is `Sendable`, and builds its own decoder at call time; it reads through
    /// `FileManager.default`, which is what every production store uses. The store
    /// is stateless over its directory, so this answers what `allContents()` would
    /// at the moment it runs, for the account signed in when it was made.
    public func allContentsReader() -> @Sendable () -> [CachedDocumentContent] {
        guard let directory else { return { [] } }
        return {
            DocumentContentCacheStore.readAllContents(
                in: directory, fileManager: .default, decoder: DocumentContentCacheStore.makeDecoder())
        }
    }

    private static func readAllContents(
        in directory: URL, fileManager: FileManager, decoder: JSONDecoder
    ) -> [CachedDocumentContent] {
        guard let urls = try? fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        else { return [] }
        return urls.compactMap { url in
            guard url.pathExtension == "json", let data = try? Data(contentsOf: url) else { return nil }
            return try? decoder.decode(CachedDocumentContent.self, from: data)
        }
    }

    public func remove(documentID: UUID) {
        guard let url = fileURL(for: documentID) else { return }
        try? fileManager.removeItem(at: url)
        changeOfflineLibrary { $0.remove(documentID) }
    }

    // MARK: - Offline library

    /// Not `.json`: everything that walks the folder takes those for bodies.
    private static let offlineLibraryName = "library.offline"
    /// Shared by every instance, as `DocumentChildrenCacheStore.memo` is.
    private static let offlineLibraryMemo = DecodedBlobMemo<OfflineLibrary>()
    /// Monotonic counter bumped when `library.offline` is written or wiped, so open editors
    /// refresh page-link chips only when the downloaded library changes.
    private static let offlineLibraryWriteRevision = Mutex<UInt64>(0)
    public static var offlineLibraryRevision: UInt64 { offlineLibraryWriteRevision.withLock { $0 } }

    /// The signed-in account's downloaded pages on this server, nil when it never started a download.
    public var offlineLibrary: OfflineLibrary? {
        guard let directory,
            let data = try? Data(contentsOf: directory.appendingPathComponent(Self.offlineLibraryName))
        else { return nil }
        return Self.offlineLibraryMemo.value(for: data) { try? decoder.decode(OfflineLibrary.self, from: $0) }
    }

    public func moveInOfflineLibrary(_ documentID: UUID, under parentID: UUID?) {
        changeOfflineLibrary { $0.move(documentID, under: parentID) }
    }

    private func changeOfflineLibrary(_ edit: (inout OfflineLibrary) -> Void) {
        guard let library = offlineLibrary else { return }
        var next = library
        edit(&next)
        if next != library { saveOfflineLibrary(next) }
    }

    /// `session` as in `save(_:during:)`: another account's list is never written here.
    public func saveOfflineLibrary(_ library: OfflineLibrary, during session: SignedInSession? = nil) {
        if let session, pinnedDirectory == nil, !session.isStill(signedInUser.session) { return }
        guard let directory, let data = try? encoder.encode(library) else { return }
        ensureDirectory(directory)
        try? data.write(to: directory.appendingPathComponent(Self.offlineLibraryName), options: .atomic)
        Self.offlineLibraryWriteRevision.withLock { $0 &+= 1 }
    }

    /// Every account's bodies, not only the signed-in one's: this is the sign-out wipe.
    public func removeAll() {
        try? fileManager.removeItem(at: pinnedDirectory ?? root)
        Self.offlineLibraryWriteRevision.withLock { $0 &+= 1 }
    }

    // MARK: - Private

    private var directory: URL? {
        if let pinnedDirectory { return pinnedDirectory }
        guard let owner = signedInUser.userID, let serverOrigin else { return nil }
        return Self.folder(root: root, owner: owner, server: serverOrigin)
    }

    private static func accountFolder(root: URL, owner: UUID) -> URL {
        root.appendingPathComponent(owner.uuidString.lowercased(), isDirectory: true)
    }

    /// `owner`'s folder for `server`: a digest of the origin, so any origin fits one path component
    /// (an encoded long one could pass the 255-byte name limit). nil for no server (a client with
    /// no address).
    private static func folder(root: URL, owner: UUID, server: String) -> URL? {
        guard !server.isEmpty else { return nil }
        return accountFolder(root: root, owner: owner)
            .appendingPathComponent(replicaDigest(Data(server.utf8)), isDirectory: true)
    }

    private func fileURL(for documentID: UUID) -> URL? {
        directory.map { Self.fileURL(for: documentID, in: $0) }
    }

    private static func fileURL(for documentID: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("\(documentID.uuidString.lowercased()).json")
    }

    private func ensureDirectory(_ directory: URL) {
        guard !fileManager.fileExists(atPath: directory.path) else { return }
        try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        // Cached content is re-downloadable from the user's own server; full
        // document bodies must not flow into iCloud/device backups. Unsaved
        // work still backs up via PendingDraftStore. The root too, so nothing
        // written beside the account folders (an older build's flat files) is
        // backed up either.
        for folder in Set([directory, pinnedDirectory == nil ? root : directory]) {
            var url = folder
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? url.setResourceValues(values)
        }
    }

    /// The eviction index comes from file modification dates: every path that
    /// bumps an entry's `syncedAt` rewrites its file at that same moment, so
    /// mtime tracks `syncedAt` and building the index never reads or decodes
    /// file contents.
    private func evictBeyondLimit(in directory: URL) {
        guard
            let urls = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.contentModificationDateKey]
            )
        else { return }
        // Downloaded pages stay until an update no longer lists them; `limit` caps the others.
        let downloaded = Set(offlineLibrary?.pages.map(\.id) ?? [])
        let index = urls.compactMap { url -> ContentCacheIndexEntry? in
            guard let id = UUID(uuidString: url.deletingPathExtension().lastPathComponent), !downloaded.contains(id)
            else { return nil }
            let date =
                (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
                ?? .distantPast
            return ContentCacheIndexEntry(id: id, syncedAt: date)
        }
        for id in contentCacheEvictions(index: index, limit: limit) {
            try? fileManager.removeItem(at: Self.fileURL(for: id, in: directory))
        }
    }
}
