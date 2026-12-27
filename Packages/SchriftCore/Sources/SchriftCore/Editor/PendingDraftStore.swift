import Foundation

/// A document edit that has been handed to the save pipeline but not yet
/// confirmed persisted by the server. Written before any network call so the
/// content survives suspension, process death, or a failed save.
///
/// `baseline` and `lastPushedMarkdown` are optional and decode as nil from drafts
/// written before they existed (legacy drafts route to the tolerance rule). They
/// let the sync path distinguish "the server moved on while I was offline" from
/// "the server only changed because my own save landed" — see `draftSyncDecision`.
/// `baseline` is supplied by the editor (the server state the edit descends from).
/// `lastPushedMarkdown` is the markdown `DocumentSaveCoordinator` last confirmed
/// pushed for this document (copied from `lastConfirmedPushMarkdown` by `enqueue`
/// and refreshed on a surviving draft in `finish`), so `draftSyncDecision` rule 1
/// can recognise our own write — including across a relaunch — and not flag a
/// false conflict against it.
public struct PendingDraft: Codable, Equatable, Sendable {
    public let documentID: UUID
    public let title: String
    public let markdown: String
    public let updatedAt: Date
    public let baseline: DraftBaseline?
    public let lastPushedMarkdown: String?
    /// The server `updated_at` of a **detected but unanswered sync conflict**, mirrored here
    /// from `DocumentSaveCoordinator.conflicts` so the **enqueue-hold survives a relaunch**.
    ///
    /// It has to be persisted, not merely re-derivable. The in-memory record alone meant a
    /// conflict the app had already *detected and shown the user* evaporated on process death:
    /// on the next launch the native open restores the draft and mounts a typeable session
    /// **before** any revalidation returns, so a save could reach `enqueue` with `conflicts`
    /// still empty — and push a full overwrite over the co-author's body the user had literally
    /// just been warned about. Rule 1 and the baseline are persisted for the same reason; the
    /// hold is no different.
    public let conflictServerUpdatedAt: Date?
    /// Presence reserves this draft for raw replay, even with the switch off.
    /// Missing on older drafts; never silently migrate those into a replica.
    public let replica: ReplicaDraftReference?
    /// The account the draft belongs to: only that account is shown or replays it. Stamped by
    /// `PendingDraftStore.save`; nil on a draft no account could be named for (see `owner`).
    public let ownerUserID: UUID?
    /// The server (`siteOrigin`) the draft belongs to: only a store for that server shows or
    /// replays it. Stamped by `PendingDraftStore.save`; nil on a draft from before servers were
    /// recorded that `assignServersToEarlierDrafts` could not place.
    public let serverOrigin: String?
    /// Whether `title` is an unconfirmed rename made in the app. Set on new replica drafts (`true`
    /// sends the title PATCH and reconciles title conflicts; `false` skips both). `nil` on older
    /// stored drafts decoded from before this field existed (treated as `true` so an unsent rename
    /// is never dropped) and on classic drafts.
    public let hasPendingTitleEdit: Bool?

    public init(
        documentID: UUID,
        title: String,
        markdown: String,
        updatedAt: Date,
        baseline: DraftBaseline? = nil,
        lastPushedMarkdown: String? = nil,
        conflictServerUpdatedAt: Date? = nil,
        replica: ReplicaDraftReference? = nil,
        ownerUserID: UUID? = nil,
        serverOrigin: String? = nil,
        hasPendingTitleEdit: Bool? = nil
    ) {
        self.documentID = documentID
        self.title = title
        self.markdown = markdown
        self.updatedAt = updatedAt
        self.baseline = baseline
        self.lastPushedMarkdown = lastPushedMarkdown
        self.conflictServerUpdatedAt = conflictServerUpdatedAt
        self.replica = replica
        self.ownerUserID = ownerUserID
        self.serverOrigin = serverOrigin
        self.hasPendingTitleEdit = hasPendingTitleEdit
    }

    /// The title a native save must still send, or nil when the server's title stands.
    public var pendingTitle: String? { hasPendingTitleEdit == false ? nil : title }

    /// A native draft's account is its replica's, whatever the stamp says.
    public var owner: UUID? { replica?.scope.ownerUserID ?? ownerUserID }

    /// A native draft's server is its replica's, whatever the stamp says.
    public var server: String? { replica?.scope.serverOrigin ?? serverOrigin }

    func owned(by owner: UUID?) -> PendingDraft {
        PendingDraft(
            documentID: documentID, title: title, markdown: markdown, updatedAt: updatedAt, baseline: baseline,
            lastPushedMarkdown: lastPushedMarkdown, conflictServerUpdatedAt: conflictServerUpdatedAt,
            replica: replica, ownerUserID: owner, serverOrigin: serverOrigin,
            hasPendingTitleEdit: hasPendingTitleEdit)
    }

    func on(server: String?) -> PendingDraft {
        PendingDraft(
            documentID: documentID, title: title, markdown: markdown, updatedAt: updatedAt, baseline: baseline,
            lastPushedMarkdown: lastPushedMarkdown, conflictServerUpdatedAt: conflictServerUpdatedAt,
            replica: replica, ownerUserID: ownerUserID, serverOrigin: server,
            hasPendingTitleEdit: hasPendingTitleEdit)
    }
}

/// Slack applied when comparing a client-stamped draft timestamp against the
/// server's `updated_at`: they come from different clocks, and a save's
/// server timestamp always lands after the client stamped the draft that
/// produced it. Within this window a stranded draft is treated as newer —
/// losing the user's own typed content is worse than replaying it over a
/// near-simultaneous web edit (full-overwrite saves are already last-writer-wins).
public let pendingDraftClockTolerance: TimeInterval = 120

/// Every draft stays on disk until its own account sends or discards it, but the plain reads
/// (`draft(for:)`, `allDrafts()`) and `remove` see only the signed-in account's on this store's
/// server — and nothing while no account is known (`SignedInUserStore` answers nil), exactly as
/// the owner-scoped create and delete stores fail closed. `allDraftsOfEveryAccount()` is every
/// account's on every server, for the protections that must hold whoever is signed in (backup
/// exclusion, replica purge, photo collection), never for showing or sending.
///
/// Stored under `<owner>|<document>|<server>`, so two accounts' — or one account's on two
/// servers — drafts of one document never replace each other. A bare `<document>` key is a draft
/// with no account to name — one from an earlier build that `assignOwnersToEarlierDrafts` could
/// not place, or one that arrived while the account was unknown. It is set aside: shown to nobody
/// and replayed by nobody, but kept. A draft with no server (`<owner>|<document>`) that
/// `assignServersToEarlierDrafts` could not place is shown nowhere too, until a server names its
/// account — a confirmed sign-in, a `/users/me/`, or a recovery while it is signed in — and files it
/// there (`assignServerToDraftsOf`).
public final class PendingDraftStore {
    static let draftsKey = "dev.llun.Schrift.pendingDrafts"
    private static let ownersAssignedKey = "dev.llun.Schrift.pendingDrafts.ownersAssigned"
    private static let earlierBlobCountKey = "dev.llun.Schrift.pendingDrafts.ownersAssigned.unreadableCount"
    private static let earlierBlobOwnerKey = "dev.llun.Schrift.pendingDrafts.ownersAssigned.unreadableOwner"
    private static let serversAssignedKey = "dev.llun.Schrift.pendingDrafts.serversAssigned"
    private static let serverlessBlobCountKey = "dev.llun.Schrift.pendingDrafts.serversAssigned.unreadableCount"
    private static let serverlessBlobServerKey = "dev.llun.Schrift.pendingDrafts.serversAssigned.unreadableServer"
    private static let serverlessBlobSignedInKey = "dev.llun.Schrift.pendingDrafts.serversAssigned.unreadableSignedIn"
    private static let quarantineKey = "dev.llun.Schrift.pendingDrafts.unreadable"
    private static let additionalQuarantineKey = "dev.llun.Schrift.pendingDrafts.unreadable.additional"
    /// Shared by every instance and every `UserDefaults`: it memoizes the decode of whatever
    /// bytes were last read, so it can never answer for bytes it did not decode — see
    /// `DecodedBlobMemo`.
    private static let memo = DecodedBlobMemo<DraftIndex>()

    /// An account on a server: what a plain read is scoped to.
    private struct Account: Hashable, Sendable {
        public let owner: UUID
        public let server: String?
    }

    /// One decoded blob, indexed once: the reads on keystroke and render paths look drafts up
    /// rather than re-deriving owners and re-sorting every draft on each call. Never scoped to a
    /// store's server: the memo is shared by stores of every server.
    private struct DraftIndex: Sendable {
        let drafts: [String: PendingDraft]
        let sorted: [PendingDraft]
        /// The newest draft per account, server and document.
        let byAccount: [Account: [UUID: PendingDraft]]

        init(_ decoded: [String: PendingDraft]) {
            drafts = PendingDraftStore.stampsFromKeys(decoded)
            sorted = drafts.values.sorted { $0.updatedAt < $1.updatedAt }
            var byAccount: [Account: [UUID: PendingDraft]] = [:]
            for draft in sorted {
                if let owner = draft.owner {
                    byAccount[Account(owner: owner, server: draft.server), default: [:]][draft.documentID] = draft
                }
            }
            self.byAccount = byAccount
        }
    }

    private let userDefaults: UserDefaults
    private let signedInUser: SignedInUserStore
    /// The server this store saves to and reads for (`siteOrigin`). nil only for a store bound to
    /// no server (the launch migrations, test fixtures), which sees only drafts with none.
    public let serverOrigin: String?
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(userDefaults: UserDefaults = .standard, serverOrigin: String? = nil) {
        self.userDefaults = userDefaults
        self.signedInUser = SignedInUserStore(userDefaults: userDefaults)
        self.serverOrigin = serverOrigin
        let encoder = JSONEncoder()
        // Millisecond precision: plain .iso8601 truncates to whole seconds,
        // which can make a draft look older than the save it raced against.
        encoder.dateEncodingStrategy = .millisecondsSince1970
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        self.decoder = decoder
    }

    /// Stamps the draft with the signed-in account (a native draft keeps its replica's, and a
    /// draft already stamped keeps its stamp) and this store's server (likewise), and replaces
    /// only that account's draft of the document on that server. Nothing saves while no account
    /// is known — pages are read-only then — so an owner-less draft is set aside under its bare
    /// document key rather than lost, shown to nobody, exactly like a set-aside draft from an
    /// earlier build. It never replaces one already there: that slot is only ever read now.
    public func save(_ draft: PendingDraft) {
        quarantineUnreadableDataIfNeeded()
        var drafts = loadAll()
        let stamped = draft.owned(by: draft.owner ?? signedInUser.userID).on(server: draft.server ?? serverOrigin)
        if let owner = stamped.owner {
            drafts = drafts.filter { !Self.isSlot(of: $0.value, as: stamped, owner: owner) }
            drafts[Self.key(owner: owner, documentID: draft.documentID, server: stamped.server)] = stamped
        } else if drafts[draft.documentID.uuidString] == nil {
            drafts[draft.documentID.uuidString] = stamped
        }
        persist(drafts)
    }

    /// The sign-in the plain reads are scoped to.
    public var session: SignedInSession { signedInUser.session }

    public func draft(for documentID: UUID) -> PendingDraft? {
        draft(for: documentID, owner: signedInUser.userID)
    }

    /// `owner`'s draft on this store's server, whoever is signed in: for work that started under
    /// that account and settles after a switch (a save landing, a replay).
    public func draft(for documentID: UUID, owner: UUID?) -> PendingDraft? {
        guard let owner else { return nil }
        return index()?.byAccount[Account(owner: owner, server: serverOrigin)]?[documentID]
    }

    public func remove(documentID: UUID) {
        remove(documentID: documentID, owner: signedInUser.userID)
    }

    public func remove(documentID: UUID, owner: UUID?) {
        guard let owner else { return }
        quarantineUnreadableDataIfNeeded()
        var drafts = loadAll()
        drafts = drafts.filter {
            $0.value.documentID != documentID || $0.value.owner != owner || $0.value.server != serverOrigin
        }
        persist(drafts)
    }

    /// No server keeps the key an earlier build wrote, which an older build can still read.
    private static func key(owner: UUID, documentID: UUID, server: String?) -> String {
        let key = "\(owner.uuidString)|\(documentID.uuidString)"
        return server.map { "\(key)|\($0)" } ?? key
    }

    /// `draft` holds the slot `stamped` replaces: the same document, account and server.
    private static func isSlot(of draft: PendingDraft, as stamped: PendingDraft, owner: UUID) -> Bool {
        draft.documentID == stamped.documentID && draft.owner == owner && draft.server == stamped.server
    }

    public func allDrafts() -> [PendingDraft] {
        guard let owner = signedInUser.userID else { return [] }
        return allDraftsOnThisServer().filter { $0.owner == owner }
    }

    /// Every account's drafts on this store's server, which the signed-in account's plain reads
    /// are drawn from. Holds and read-only pages also count drafts waiting for a server
    /// (`allDraftsOnThisServerOrWaiting`). Never for sending — that is the signed-in account's alone.
    func allDraftsOnThisServer() -> [PendingDraft] {
        allDraftsOfEveryAccount().filter { $0.server == serverOrigin }
    }

    /// This server's drafts and every account's still waiting for a server: its account's next
    /// confirmed sign-in (`assignServerToDraftsOf`) may file it here. For the protections that
    /// must already hold for it (read-only pages, conflict holds), never for showing or sending.
    public func allDraftsOnThisServerOrWaiting() -> [PendingDraft] {
        allDraftsOfEveryAccount().filter { $0.server == serverOrigin || ($0.server == nil && $0.owner != nil) }
    }

    /// Every account's drafts on every server.
    public func allDraftsOfEveryAccount() -> [PendingDraft] {
        index()?.sorted ?? []
    }

    /// Run once, at launch before any sign-in can name an account: drafts from an earlier build
    /// carry no owner, so they go to the account signed in at that moment. With none known (signed
    /// out, or a login handover not yet confirmed — which may be another account's) they are set
    /// aside instead, and the flag keeps a later sign-in from claiming them. Native drafts need
    /// nothing: their replica names the account.
    ///
    /// Blobs that do not decode yet (live or quarantined) are earlier-build drafts too, but their
    /// repair can come at any later launch, under any account. So the account signed in now is
    /// recorded with how many such blobs there are, and `recoverQuarantinedDrafts` gives exactly
    /// that account — or nobody — their ownerless drafts.
    public func assignOwnersToEarlierDrafts() {
        guard !userDefaults.bool(forKey: Self.ownersAssignedKey) else { return }
        let owner = signedInUser.userID
        if let data = userDefaults.data(forKey: Self.draftsKey), var drafts = decoded(data)?.drafts, let owner {
            for (key, draft) in drafts where draft.owner == nil {
                drafts[key] = nil
                drafts[Self.key(owner: owner, documentID: draft.documentID, server: draft.server)] =
                    draft.owned(by: owner)
            }
            persist(drafts)
        }
        // Quarantined first, so the count is of the blobs actually retained (a live blob equal to
        // one already quarantined is not retained twice): the first `count` recovery blobs are
        // exactly these, and any later one is not.
        quarantineUnreadableDataIfNeeded()
        let unreadable = quarantinedData.count
        if unreadable > 0 {
            userDefaults.set(unreadable, forKey: Self.earlierBlobCountKey)
            userDefaults.set(owner?.uuidString, forKey: Self.earlierBlobOwnerKey)
        }
        userDefaults.set(true, forKey: Self.ownersAssignedKey)
    }

    /// Run once, at launch after `assignOwnersToEarlierDrafts` and before any sign-in, on a store
    /// bound to the stored server — the last one a sign-in was confirmed for, whether or not an
    /// account is signed in now: drafts from before servers were recorded go where `ServerEvidence`
    /// places them. Ownerless drafts and the signed-in account's go to the stored server; any other
    /// owned draft (written perhaps on another server) waits until its server next names that
    /// account — a confirmed sign-in, a `/users/me/` on Home or Profile, or a repair while signed in
    /// — which files it (`assignServerToDraftsOf`). Only an ownerless draft left without one — no
    /// server was ever stored — stays set aside for good: the flag keeps a later sign-in, perhaps to
    /// another server, from claiming it. Two drafts placed in one account's slot keep the newer, as
    /// `recoverQuarantinedDrafts` does.
    ///
    /// Blobs that do not decode yet are recorded with that same server (or none) and the account
    /// signed in now, which `recoverQuarantinedDrafts` places their drafts with no server by.
    public func assignServersToEarlierDrafts() {
        guard !userDefaults.bool(forKey: Self.serversAssignedKey) else { return }
        let server = serverOrigin
        let signedIn = signedInUser.userID
        if let data = userDefaults.data(forKey: Self.draftsKey), var drafts = decoded(data)?.drafts {
            let evidence = ServerEvidence(userDefaults: userDefaults)
            Self.placeServerlessDrafts(in: &drafts) {
                evidence.server(for: $0, stored: server, signedIn: signedIn)
            }
            persist(drafts)
        }
        quarantineUnreadableDataIfNeeded()
        let unreadable = quarantinedData.count
        if unreadable > 0 {
            userDefaults.set(unreadable, forKey: Self.serverlessBlobCountKey)
            userDefaults.set(server, forKey: Self.serverlessBlobServerKey)
            userDefaults.set(signedIn?.uuidString, forKey: Self.serverlessBlobSignedInKey)
        }
        userDefaults.set(true, forKey: Self.serversAssignedKey)
    }

    /// `owner` was just named by this store's server (a confirmed sign-in, a `/users/me/`, or the
    /// signed-in account after a repair): its drafts the launch left with
    /// no server (another account's then) are this server's — an account id belongs to one server —
    /// unless their own evidence names another. Never touches another account's drafts.
    public func assignServerToDraftsOf(_ owner: UUID) {
        guard let server = serverOrigin, var drafts = index()?.drafts,
            drafts.values.contains(where: { $0.server == nil && $0.owner == owner })
        else { return }
        let evidence = ServerEvidence(userDefaults: userDefaults)
        Self.placeServerlessDrafts(in: &drafts) {
            $0.owner == owner ? evidence.server(for: $0, stored: server, signedIn: owner) : nil
        }
        persist(drafts)
    }

    /// Moves each draft with no server stamp that `place` names a server for into that server's
    /// slot; of two drafts in one slot the newer is kept.
    private static func placeServerlessDrafts(
        in drafts: inout [String: PendingDraft], _ place: (PendingDraft) -> String?
    ) {
        for (key, draft) in drafts where draft.serverOrigin == nil {
            guard let assigned = place(draft) else { continue }
            drafts[key] = nil
            let placed = draft.on(server: assigned)
            let newKey = placed.owner.map { Self.key(owner: $0, documentID: draft.documentID, server: assigned) }
            if let kept = drafts[newKey ?? key], kept.updatedAt >= placed.updatedAt { continue }
            drafts[newKey ?? key] = placed
        }
    }

    /// Where a draft from before servers were recorded belongs. Its own evidence first: its
    /// replica's server, then the server a pending create under its local or posted id was minted
    /// against, then the one a queued photo its body names was. Only then `stored`, the last
    /// server a sign-in was confirmed for, and that only for a draft with no owner or `signedIn`'s:
    /// any other account's may have been written on another server, so it waits until its own
    /// server names that account rather than be filed where it is hidden for good.
    private struct ServerEvidence {
        private let creates: [UUID: String]
        private let photos: [UUID: String]

        init(userDefaults: UserDefaults) {
            var creates: [UUID: String] = [:]
            for create in PendingDocumentCreateStore(userDefaults: userDefaults).allCreates()
            where !create.serverOrigin.isEmpty {
                creates[create.localID] = create.serverOrigin
                if let posted = create.syncedServerID { creates[posted] = create.serverOrigin }
            }
            self.creates = creates
            var photos: [UUID: String] = [:]
            for photo in PendingAttachmentStore(userDefaults: userDefaults).allAttachments()
            where !photo.serverOrigin.isEmpty {
                photos[photo.localID] = photo.serverOrigin
            }
            self.photos = photos
        }

        public func server(for draft: PendingDraft, stored: String?, signedIn: UUID?) -> String? {
            if let server = draft.server ?? creates[draft.documentID] ?? photoServer(named: draft.markdown) {
                return server
            }
            guard draft.owner == nil || draft.owner == signedIn else { return nil }
            return stored
        }

        private func photoServer(named markdown: String) -> String? {
            guard !photos.isEmpty, markdownReferencesPendingAttachment(markdown) else { return nil }
            return parseEditorBlocks(markdown).lazy.compactMap { block -> String? in
                guard case .image(_, let url) = block.kind, let id = pendingAttachmentID(fromPlaceholderURL: url)
                else { return nil }
                return photos[id]
            }.first
        }
    }

    /// There is stored draft data and it does not decode — so the drafts are **unknown**,
    /// not absent.
    ///
    /// `loadAll` is all-or-nothing, so one undecodable blob makes every `draft(for:)` answer
    /// nil. Read as "there is no draft" that is merely invisible, which is how the app behaved
    /// before the create replay existed. The replay is what turns that read into *destroyed*
    /// content: it POSTs a document whose body it believes empty and then deletes the create
    /// record, which is the only thing that could have driven a recovery after a shipped
    /// decode fix. So it asks this first. (Not the only irreversible consumer, though —
    /// `DocumentSaveCoordinator.init`'s conflict rehydration reads the same empty answer and
    /// silently drops every persisted hold, after which the next `enqueue` full-overwrites a
    /// server body the user was warned about. That one predates the replay.)
    ///
    /// Sticky across writes and launches. Before reusing an unreadable live key,
    /// retain its bytes separately; a second corrupt blob must survive too.
    /// Only explicit successful recovery releases this hold.
    ///
    /// Corollary inherited from that store: **every field added to `PendingDraft` or
    /// `DraftBaseline` must stay Optional-on-decode.** A non-optional addition makes this
    /// return true for every existing device and gate replay until recovery.
    public var holdsUnreadableData: Bool {
        !quarantinedData.isEmpty || liveDataIsUnreadable
    }

    private var liveDataIsUnreadable: Bool {
        guard let data = userDefaults.data(forKey: Self.draftsKey) else { return false }
        return decoded(data) == nil
    }

    /// Recovery payloads are document content: never log them or purge them on
    /// sign-out. The first slot keeps the same layout as the other draft stores.
    private var quarantinedData: [Data] {
        let first = userDefaults.data(forKey: Self.quarantineKey).map { [$0] } ?? []
        return first + (userDefaults.array(forKey: Self.additionalQuarantineKey) as? [Data] ?? [])
    }

    private func quarantineUnreadableDataIfNeeded() {
        guard liveDataIsUnreadable, let data = userDefaults.data(forKey: Self.draftsKey) else { return }
        if userDefaults.data(forKey: Self.quarantineKey) == nil {
            userDefaults.set(data, forKey: Self.quarantineKey)
        } else if !quarantinedData.contains(data) {
            var additional = userDefaults.array(forKey: Self.additionalQuarantineKey) as? [Data] ?? []
            additional.append(data)
            userDefaults.set(additional, forKey: Self.additionalQuarantineKey)
        }
        userDefaults.removeObject(forKey: Self.draftsKey)
    }

    /// Retry after a decoder repair. Merge only when *all* retained blobs can
    /// be decoded, keep newer live edits, and write before clearing recovery
    /// slots. Repeating after an interruption is idempotent. The caller decides
    /// when to retry; routine reads never silently resolve unknown work.
    @discardableResult
    public func recoverQuarantinedDrafts() -> Bool {
        quarantineUnreadableDataIfNeeded()
        guard !quarantinedData.isEmpty else { return true }
        var drafts = loadAll()
        let earlierBlobs = userDefaults.integer(forKey: Self.earlierBlobCountKey)
        let earlierOwner = userDefaults.string(forKey: Self.earlierBlobOwnerKey).flatMap(UUID.init(uuidString:))
        let serverlessBlobs = userDefaults.integer(forKey: Self.serverlessBlobCountKey)
        let serverlessServer = userDefaults.string(forKey: Self.serverlessBlobServerKey)
        let signedInThen = userDefaults.string(forKey: Self.serverlessBlobSignedInKey).flatMap(UUID.init(uuidString:))
        let evidence = ServerEvidence(userDefaults: userDefaults)
        for (index, data) in quarantinedData.enumerated() {
            guard let recovered = decoded(data)?.drafts else { return false }
            for (key, draft) in recovered {
                // An earlier-build draft goes to the account (and server) recorded at the first
                // launch of the build that assigned them, never to whoever is signed in at the repair.
                let isEarlier = index < earlierBlobs && draft.owner == nil && !key.contains("|")
                var draft = isEarlier ? draft.owned(by: earlierOwner) : draft
                if index < serverlessBlobs, draft.serverOrigin == nil {
                    draft = draft.on(
                        server: evidence.server(for: draft, stored: serverlessServer, signedIn: signedInThen))
                }
                guard let owner = draft.owner else {
                    if let live = drafts[key], live.updatedAt >= draft.updatedAt { continue }
                    drafts[key] = draft
                    continue
                }
                // One draft per account, server and document, whichever key either copy sat under.
                let existing = drafts.filter { Self.isSlot(of: $0.value, as: draft, owner: owner) }
                if existing.values.contains(where: { $0.updatedAt >= draft.updatedAt }) { continue }
                for liveKey in existing.keys { drafts[liveKey] = nil }
                drafts[Self.key(owner: owner, documentID: draft.documentID, server: draft.server)] = draft
            }
        }
        guard let data = try? encoder.encode(drafts) else { return false }
        userDefaults.set(data, forKey: Self.draftsKey)
        userDefaults.removeObject(forKey: Self.quarantineKey)
        userDefaults.removeObject(forKey: Self.additionalQuarantineKey)
        userDefaults.removeObject(forKey: Self.earlierBlobCountKey)
        userDefaults.removeObject(forKey: Self.earlierBlobOwnerKey)
        userDefaults.removeObject(forKey: Self.serverlessBlobCountKey)
        userDefaults.removeObject(forKey: Self.serverlessBlobServerKey)
        userDefaults.removeObject(forKey: Self.serverlessBlobSignedInKey)
        // The account signed in now is this server's: its recovered drafts left waiting are filed.
        if let owner = signedInUser.userID { assignServerToDraftsOf(owner) }
        return true
    }

    /// An older build re-encodes every draft without `ownerUserID` or `serverOrigin`, so the
    /// key's owner prefix and server suffix stand in for the stamps it dropped.
    private func loadAll() -> [String: PendingDraft] {
        index()?.drafts ?? [:]
    }

    private func index() -> DraftIndex? {
        userDefaults.data(forKey: Self.draftsKey).flatMap(decoded)
    }

    private static func stampsFromKeys(_ drafts: [String: PendingDraft]) -> [String: PendingDraft] {
        drafts.reduce(into: [:]) { result, entry in
            let key = entry.key
            var draft = entry.value
            let parts = key.split(separator: "|", maxSplits: 2)
            let keyOwner = parts.count >= 2 ? UUID(uuidString: String(parts[0])) : nil
            let keyServer = parts.count == 3 ? String(parts[2]) : nil
            if draft.owner == nil, keyOwner != nil { draft = draft.owned(by: keyOwner) }
            if draft.serverOrigin == nil, keyServer != nil { draft = draft.on(server: keyServer) }
            result[key] = draft
        }
    }

    /// The blob's decode, memoized on its bytes: a read with no write since the last one costs a
    /// byte comparison, not a decode of every draft body. nil means undecodable, exactly as the
    /// direct `try? decode` it replaces.
    private func decoded(_ data: Data) -> DraftIndex? {
        Self.memo.value(for: data) { (try? decoder.decode([String: PendingDraft].self, from: $0)).map(DraftIndex.init) }
    }

    private func persist(_ drafts: [String: PendingDraft]) {
        guard let data = try? encoder.encode(drafts) else { return }
        userDefaults.set(data, forKey: Self.draftsKey)
    }
}
