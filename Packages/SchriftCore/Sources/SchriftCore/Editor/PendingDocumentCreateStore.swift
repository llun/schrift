import Foundation

/// A document the user created **on this device** that the server has never seen.
///
/// The server assigns document ids (and `path`, `depth`, the timestamps) — there is no
/// client-supplied-id mechanism — so a document created offline exists under a
/// client-minted `localID` until a create replay POSTs it and migrates everything keyed
/// by that id onto the real one.
///
/// This record is deliberately *not* a flag on `PendingDraft`. The draft carries the
/// title and body already, but it is removed by several legitimate paths (a landed save,
/// a resolved conflict), and a document created but never typed into has no draft content
/// at all — yet still has to be POSTed. The record is what says "this exists", separately
/// from "this has unsaved text".
public struct PendingDocumentCreate: Codable, Equatable, Sendable {
    /// Client-minted. The server never sees it; it is the key every local store uses
    /// until the replay migrates them.
    public let localID: UUID
    /// The title at creation time. A rename made before the replay lives on the draft,
    /// which is what the replay actually POSTs — this is the fallback.
    public let title: String
    /// The parent's id — a **server** id, nil for a root document, or the `localID` of
    /// another record that has not been POSTed yet (a sub-page created under a document this
    /// device also created). The last case is why `runCreatePass` carries a dependency gate:
    /// it refuses to send a record whose `parentID` still names a pending one, because that
    /// POST would address `documents/{local-uuid}/children/`.
    ///
    /// `var` for two rewrites, and they are not the same kind of thing. **The dependency
    /// rewrite** is bookkeeping: `migrateCreatedDocument` repoints every child at the id the
    /// server just assigned, immediately before dropping the parent's record, which is what
    /// lets the pass carry on and send them. **The promote-to-root rewrite** is a degradation:
    /// the replay sets it to nil and retries as a root create, trading the document's
    /// *placement* to avoid stranding its content — and only on the one answer that justifies
    /// it, the probe finding the parent **gone** (404). Never a bare 403 — an ancestor-access
    /// recompute 403s transiently and would 403 the create too — and never on the bare create
    /// failure alone. A reachable parent means the create was rejected on its own merits,
    /// which is terminal rather than a re-parent. See `handleCreateFailure`'s probe.
    public var parentID: UUID?
    /// Replay order, and the synthetic document's dates.
    public let createdAt: Date
    /// The server this record was minted against (`siteOrigin`), which decides whether it
    /// may be **sent** — never whether it is protected (see `isPendingCreate`).
    public let serverOrigin: String
    /// The user who created it, when known. Origin alone identifies the *server*, not the
    /// *account*, and records deliberately survive sign-out — so user B signing in to the
    /// same server would otherwise inherit user A's unsynced documents and POST them into
    /// B's account. Checked by the replay, which can await `/users/me/`; the coordinator is
    /// built before that returns, so it cannot gate on this at mirror time.
    ///
    /// Optional, and every field added here must stay Optional-on-decode: the store decodes
    /// the whole blob in one `try?`, so a single undecodable record silently drops **all**
    /// of them — which, with the holds keyed off those records, would turn a schema slip
    /// into content loss rather than degraded behavior.
    public let ownerUserID: UUID?
    /// Set the instant the create POST lands, **before** anything is migrated. It is the
    /// two-phase checkpoint that keeps a relaunch from POSTing a second copy: a record
    /// found with this set skips straight to migration. Nothing else can close that
    /// window — the backend supports no idempotency key.
    public var syncedServerID: UUID?
    /// The title the create POST actually **sent**, stamped beside `syncedServerID`.
    ///
    /// The migration needs to know whether the local side has renamed *since the server
    /// learned the name*, and neither of the two obvious proxies answers that. `title` is the
    /// **mint** title and never moves, so a rename made before the POST reads as "renamed"
    /// forever — and the resume would then push that now-stale title over a newer rename made
    /// under the server id, which is the loss the discriminator exists to prevent, one step
    /// over. `serverTitle` is the server's *current* title, which is the thing being compared
    /// against. Only what was sent settles it.
    ///
    /// Optional-on-decode like every field here; nil means "not checkpointed, or a record
    /// written before this field existed", and the migration falls back to the mint title,
    /// which is the pre-existing behaviour.
    public var postedTitle: String?
    /// Set when a create POST failed in a way that leaves us **unable to tell whether the
    /// server created the document** — in practice a `.decoding` failure, which arrives
    /// *after a 2xx* — so the server very likely built the document, though not certainly:
    /// `performRequest` accepts any `200..<300`, and a gateway answering `200` with an HTML
    /// body created nothing. Retrying is therefore not a free retry: it very likely POSTs a
    /// second document and abandons the first.
    ///
    /// This is the one failure that has to survive the process — but not the only one that
    /// is ambiguous about whether the server built the document. `performRequest` wraps a
    /// dropped or timed-out response into `.network`, which can equally hide a POST the
    /// server applied (`start`'s catch records the same ambiguity for saves). That one is
    /// deliberately left retryable: a create that never reached the server must retry, and
    /// there is no idempotency key to tell the two apart, so the accepted cost is one
    /// orphaned empty document per lost response. What separates `.decoding` is that it
    /// arrives *after* a 2xx, so a retry is very likely a duplicate rather than possibly
    /// one — which is what earns it a persistent block instead of a free retry.
    ///
    /// Every failure on the merits (a validation 400) proves nothing was created, so it stays the in-memory
    /// `.failed` state that `init` deliberately re-seeds to `.pendingSync` — a relaunch
    /// retries and costs nothing. A decode failure is the opposite: `docs/standards/networking.md` records
    /// this having happened here for real (`is_favorite` decoded as a required `Bool`
    /// failed every create *after* the server had built the document, "quietly littering
    /// the server with them"), and with a per-launch replay that becomes one orphaned
    /// document per launch, forever.
    ///
    /// **Scoped to the build that set it** (`replayBlockedBuild`), which is what keeps this
    /// from being worse than the bug it fixes. A blanket block would make the cited incident
    /// *unrecoverable by an app update*: every affected record is stamped, the fix ships, and
    /// the pass keeps skipping records that the new build could now decode perfectly — where
    /// before this field the bug at least self-healed on the first launch after the fix. So
    /// the block means "*this* build could not read the response", and a different build
    /// retries once. That also bounds the littering it prevents to one orphan per app
    /// version rather than one per launch.
    ///
    /// Giving the user a way to retry or discard within a build still belongs with the create
    /// UI that can present it.
    public var replayBlockedAt: Date?
    /// The app build that set `replayBlockedAt`. Optional-on-decode like everything here, and
    /// a record carrying a stamp with no build is treated as blocked for *no* build — an
    /// unknown blocker cannot be shown to still apply.
    ///
    /// If the *running* build is unknown (an empty `CFBundleVersion`), the stamp matches and
    /// the block is permanent. That is deliberate: the alternative — never blocking — is the
    /// re-POST-every-launch loop this field exists to stop, and the file's ranking is that a
    /// duplicate is unrecoverable where a delayed retry is not. Unreachable in a shipped
    /// build anyway; `project.yml` sets `CURRENT_PROJECT_VERSION` and CI overrides it with the
    /// run number.
    public var replayBlockedBuild: String?

    public init(
        localID: UUID,
        title: String,
        parentID: UUID? = nil,
        createdAt: Date,
        serverOrigin: String,
        ownerUserID: UUID? = nil,
        syncedServerID: UUID? = nil,
        postedTitle: String? = nil,
        replayBlockedAt: Date? = nil,
        replayBlockedBuild: String? = nil
    ) {
        self.localID = localID
        self.title = title
        self.parentID = parentID
        self.createdAt = createdAt
        self.serverOrigin = serverOrigin
        self.ownerUserID = ownerUserID
        self.syncedServerID = syncedServerID
        self.postedTitle = postedTitle
        self.replayBlockedAt = replayBlockedAt
        self.replayBlockedBuild = replayBlockedBuild
    }

    /// Whether this build should skip the record. A stamp from a *different* build is spent:
    /// that build's inability to read the create response says nothing about this one's.
    public func isReplayBlocked(forBuild build: String) -> Bool {
        replayBlockedAt != nil && replayBlockedBuild == build
    }
}

/// Documents created on this device and not yet POSTed. Follows the repo's
/// UserDefaults-store conventions (reverse-DNS key, injectable defaults, `try?` returning
/// a safe empty default, millisecond dates because `createdAt` carries replay order).
///
/// Backup-**included**, like `PendingDraftStore` and unlike `DocumentContentCacheStore`:
/// for a document that exists nowhere else, this record and the draft beside it are the
/// only copies of the user's work.
public final class PendingDocumentCreateStore {
    private static let createsKey = "dev.llun.Schrift.pendingCreates"
    /// Where an undecodable blob is moved before the live key is reused, so a schema slip
    /// costs the records' *usability* rather than their bytes.
    private static let quarantineKey = "dev.llun.Schrift.pendingCreates.unreadable"

    private let userDefaults: UserDefaults
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        self.encoder = encoder
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        self.decoder = decoder
    }

    public func save(_ create: PendingDocumentCreate) {
        // Before the first write of a session that found the blob unreadable — otherwise
        // this `loadAll` reads `[:]` and the `persist` below silently overwrites records we
        // could not decode but which are still someone's only copy of a document.
        quarantineUnreadableDataIfNeeded()
        var creates = loadAll()
        creates[create.localID.uuidString] = create
        persist(creates)
    }

    public func create(for localID: UUID) -> PendingDocumentCreate? {
        loadAll()[localID.uuidString]
    }

    public func remove(localID: UUID) {
        remove(localIDs: [localID])
    }

    /// Remove several records in **one** write, which the sub-page delete needs and a loop of
    /// `remove(localID:)` cannot give it. Every method here is a read-modify-write of a single
    /// blob, so a loop leaves intermediate states on disk in which part of a subtree is gone
    /// and the rest is not — and a record whose parent's record has been removed is one
    /// `runCreatePass`'s dependency gate no longer holds, so it would POST under an id the
    /// server has never seen, be re-rooted by the probe, and resurrect as a root document the
    /// user had just deleted. One write makes that state unrepresentable.
    public func remove(localIDs: [UUID]) {
        // Same reasoning as `save`: this is a read-modify-write, so on a corrupt blob the
        // `loadAll` below reads `[:]` and the `persist` overwrites it. Unreachable through
        // the coordinator today — `removePendingCreate` returns early when the id isn't in
        // the mirror, and corruption empties the mirror — but every read-modify-write here
        // has to quarantine, or the guarantee depends on which caller happens to run first.
        quarantineUnreadableDataIfNeeded()
        var creates = loadAll()
        for localID in localIDs { creates[localID.uuidString] = nil }
        persist(creates)
    }

    /// Oldest first — the order a replay POSTs them in. The `localID` tie-break makes that
    /// order *deterministic* rather than approximate: `values` has no defined order, Swift's
    /// `sorted` is not stable, and `Date()` is not monotonic across a clock change.
    ///
    /// It is deterministic, not a guarantee about arrival: `runCreatePass` `continue`s past a
    /// record that is skipped, blocked or failed, so a newer record can still reach the server
    /// before an older one that was passed over. **Do not build ordering on this** — records
    /// do carry a dependency now (a sub-page names the parent that must exist first), and what
    /// enforces it is `runCreatePass`'s gate on the parent's record still being pending, not
    /// this order. The order is only an optimization on top: because a parent is minted before
    /// any child of it, oldest-first usually lets the whole chain replay in a single pass
    /// rather than one level per trigger. A clock change that reverses two of them costs a
    /// trigger and nothing else.
    public func allCreates() -> [PendingDocumentCreate] {
        loadAll().values.sorted { orderedByCreation($0, $1) }
    }

    /// There is stored data, and it does not decode — so the records are **unknown**,
    /// which is a different thing from "there are none".
    ///
    /// The distinction is load-bearing rather than pedantic: the holds key off these
    /// records, and `runSyncPass` marks a classic draft failed on 404/403 (and stamps a
    /// conflict on `.discardServerWins`). Reading a corrupt blob as "no local documents
    /// exist" would disarm every hold and let the next sync pass stamp `.failed` or a
    /// conflict onto offline-created classic documents whose records are merely unreadable
    /// (nothing is deleted either way). The coordinator asks this at init and suppresses
    /// both branches for classic drafts while create records are unknown.
    ///
    /// Every other draft-mutating path falls into one of two classes, neither of which can
    /// fire under corruption. Some require a *successful* server interaction with that
    /// **client-minted** id — a landed PATCH, a 200 `formattedContent`, a successful DELETE
    /// (`resolveConflictKeepingServer`, `finish`'s success and discarded branches) — and a
    /// client-minted id can never get one. The rest are the replay's own (the migration's
    /// draft move, the `.notFound` take-back, the adopt-the-server branch,
    /// `discardPendingWork`'s checkpointed branch), and they read the same empty mirror a
    /// corrupt blob produces, so they never run at all. (Note the first criterion is about
    /// the *local* id: a draft under a checkpointed record's **server** id gets a 200
    /// `formattedContent` perfectly well, which is why both the 404/403 refusal and
    /// `.discardServerWins` branches in `runSyncPass` carry an explicit `createStoreUnreadable`
    /// guard for classic drafts rather than resting on this argument.) Under corruption a
    /// classic local document's draft stays untouched rather than being marked failed or
    /// conflicted (a native local create with `replica != nil` is marked `.failed` before
    /// that guard, though nothing is deleted either way).
    /// **Sticky across launches, deliberately.** Quarantining preserves the record *bytes*,
    /// but on its own it leaves the live key clean, so the next launch would re-arm those
    /// `runSyncPass` branches against classic drafts belonging to the unknown records. A
    /// surviving quarantine therefore keeps answering true.
    ///
    /// The cost is that classic 404/403 refusals and legacy conflicts stop stamping on this
    /// device until the quarantine is cleared, which nothing does yet. That is the right side
    /// to err on — leaving drafts untouched is recoverable — and clearing it belongs with the
    /// recovery affordance the docs already record as owed.
    public var holdsUnreadableData: Bool {
        userDefaults.data(forKey: Self.quarantineKey) != nil || liveDataIsUnreadable
    }

    /// Whether the **live** key currently holds something that won't decode. Distinct from
    /// `holdsUnreadableData`, which is sticky: this one drives *quarantining*, and reading
    /// the sticky answer here would make the first write after a quarantine move the new,
    /// healthy blob aside as well.
    private var liveDataIsUnreadable: Bool {
        guard let data = userDefaults.data(forKey: Self.createsKey) else { return false }
        return (try? decoder.decode([String: PendingDocumentCreate].self, from: data)) == nil
    }

    /// Move an undecodable blob aside so the next write cannot silently destroy it.
    ///
    /// Without this the fail-safe above buys exactly one process: `save` reads through
    /// `loadAll`, which answers `[:]` for a corrupt blob, and `persist` then **overwrites**
    /// it — so the first document created after a corrupt read wipes the unknown records,
    /// and the *next* launch sees a healthy store and stamps `.failed` or a conflict onto
    /// precisely the classic drafts the fail-safe was protecting (nothing is deleted either
    /// way). Quarantining makes the recovery non-destructive: the bytes
    /// survive under a separate key for inspection, and the live key starts clean.
    private func quarantineUnreadableDataIfNeeded() {
        guard liveDataIsUnreadable, let data = userDefaults.data(forKey: Self.createsKey) else { return }
        // First corruption wins. A second one would mean the store was already rebuilt after
        // the first, so the earlier blob is the one still holding records nothing else has —
        // and overwriting it to save a copy of a store we know was reset is the wrong trade.
        if userDefaults.data(forKey: Self.quarantineKey) == nil {
            userDefaults.set(data, forKey: Self.quarantineKey)
        }
        userDefaults.removeObject(forKey: Self.createsKey)
    }

    private func loadAll() -> [String: PendingDocumentCreate] {
        guard let data = userDefaults.data(forKey: Self.createsKey),
            let creates = try? decoder.decode([String: PendingDocumentCreate].self, from: data)
        else {
            return [:]
        }
        return creates
    }

    private func persist(_ creates: [String: PendingDocumentCreate]) {
        guard let data = try? encoder.encode(creates) else { return }
        userDefaults.set(data, forKey: Self.createsKey)
    }
}

/// Replay order: `createdAt`, then `localID` so equal timestamps still order the same way
/// on every run. Shared by the store's ascending listing and the coordinator's descending
/// (newest-first) one, so the two can never disagree about what "same instant" means.
public func orderedByCreation(_ lhs: PendingDocumentCreate, _ rhs: PendingDocumentCreate) -> Bool {
    if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
    return lhs.localID.uuidString < rhs.localID.uuidString
}

/// The `Document` value the UI navigates to and renders rows for, for a document that
/// exists only on this device.
///
/// Every field the server would own is either the record's own (`id`, `title`, the dates)
/// or an inert placeholder: `path` is a treebeard segment allocated from sibling ordering
/// and cannot be computed here, and `depth`/`numchild` are its tree bookkeeping. Nothing
/// in the app reads them — which is exactly why a synthetic document must **never** be
/// written into `DocumentCacheStore` or `DocumentChildrenCacheStore`, where it would
/// afterwards be indistinguishable from a real one. Lists merge it in at read time
/// instead (`mergedWithLocalDocuments`).
///
/// The abilities are the honest set: editing is local and works, and sharing, favoriting
/// and duplicating are server calls against an id the server has never seen.
///
/// **`destroy` stays false even though deleting one now works**, which reads as a
/// contradiction and is not. Nothing consults these abilities to decide whether to offer
/// Delete — the Options sheet asks `isLocalDocument` and takes the local branch — so
/// flipping it would change no behaviour, while leaving it false keeps this dictionary
/// meaning one thing throughout: *what the server would let you do with this id*, which is
/// nothing, because it does not know the id. `childrenCreate` is false for the same reason,
/// and reads by nobody — creating a sub-page under a local parent *does* work now (it mints
/// a second record, which the replay sends once the parent has a server id), and the
/// affordances decide that for themselves. Flipping this to true would say the server would
/// allow a `POST documents/{local-uuid}/children/`, which it would answer with a 404.
///
/// `title` is the record's, i.e. the title at creation time. Callers that can see the
/// draft should prefer the draft's — the user may have renamed the document since, and
/// `DocumentSaveCoordinator.pendingLocalDocuments` does exactly that overlay.
public func localDocument(from create: PendingDocumentCreate) -> Document {
    var abilities = DocumentAbilities()
    abilities.update = true
    abilities.partialUpdate = true
    return Document(
        id: create.localID,
        title: create.title,
        excerpt: nil,
        abilities: abilities,
        linkReach: .restricted,
        linkRole: .reader,
        computedLinkReach: nil,
        computedLinkRole: nil,
        isFavorite: false,
        depth: 1,
        numchild: 0,
        path: "",
        createdAt: create.createdAt,
        updatedAt: create.createdAt,
        userRole: .owner,
        creator: nil)
}

/// Fold documents that exist only on this device into a fetched list, local ones first.
///
/// Applied at **read** time, never persisted. A list load replaces its array and its cache
/// entry wholesale, so a locally-inserted row would simply vanish on the next successful
/// fetch; merging on read is what survives that.
///
/// Takes `[Document]` on both sides so it composes directly with
/// `DocumentSaveCoordinator.pendingLocalDocuments(parentID:)`, which is what already
/// applies the parent filter, the origin scoping and the newest-first order. Taking records
/// instead left the only reachable source `createStore.allCreates()` — every origin and
/// every parent — which would have leaked other servers' documents into a list.
///
/// The id de-duplication is a cheap guard against the caller handing overlapping lists; it
/// is **not** a solution to the replay window, and an earlier comment here wrongly claimed
/// it was. After a replay the fetched row carries the *server* id while a not-yet-torn-down
/// record still surfaces under its `localID`, so no id-based filter can match the two. That
/// window belongs to the replay, which must stop surfacing a record once its
/// `syncedServerID` is set — the id a document is *known by* changes there, and nothing on
/// this side can infer it.
public func mergedWithLocalDocuments(fetched: [Document], local: [Document]) -> [Document] {
    guard !local.isEmpty else { return fetched }
    let fetchedIDs = Set(fetched.map(\.id))
    return local.filter { !fetchedIDs.contains($0.id) } + fetched
}
