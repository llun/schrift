# Instant Local Document Content + Background Sync

> **Living design document** for Schrift's offline reading and background-sync
> model — the on-device content cache, the list caches, and the rules that keep a
> full-overwrite save from ever eating content. Kept current with the shipped
> app; update it in place when behavior changes. See also
> [`architecture.md`](architecture.md) for the overall architecture and
> [`AGENTS.md`](../AGENTS.md) for the operational conventions.

> **Native typing activation:** eligible Docs 6 documents type into a durable
> replica and save through the coordinator; see "Native typing activation" below. Old
> Markdown-draft migration, local-create key migration and a total shadow for
> rich documents are not done. The checkpoints below record how the components
> were built.

> **Typing component checkpoint:** the native input coordinator and command/echo
> path now exist and are covered by `NativeTypingTests`. Explicitly enabled test
> sessions journal each incremental update before its echo reaches storage. Input
> stays within one indexed simple-text block; separators, placeholders, malformed
> ranges are refused before mutation. Marked (IME) input is now a PR03 composition
> (see "Provisional IME text" below); only unsupported shapes still switch to a
> preserved read-only state with an explanation. System undo arrived in PR07b:
> each undo or redo is one journaled command saved through the outbox like typing.
> A failed append stops authoring and retains unconfirmed update bytes without
> publishing the rejected edit. Production opening still does not enable typing:
> coordinator save/reopen and migration ownership must be integrated first.

> **Save/restore component checkpoint:** `ReplicaSaveAdapter` now uses the shared
> coordinator for raw Docs 6 PATCH batches, body acknowledgment, title half-land,
> permission errors and conflicts. Optional replica provenance prevents raw drafts
> from replaying through a Markdown writer. A5's live-replica skip is preserved.
> `NativeEditorSession.restore` provides raw offline replay and a fresh author ID;
> remote integration journals before display. Production opening/reconnect,
> permanent rollback ownership, sign-in generation guards and shadow refresh for
> journal revisions newer than a saved reference are still pending. The shipping
> native route remains read-only.

## Native replica persistence foundation (PR02a checkpoint)

`ReplicaManifest` stamps server origin, authenticated account, collaboration org,
document, format, generation, revision, checkpoint sequence, journal order, local
outbox sequences and HTTP acknowledgment. SHA-256 checks cover the manifest and
each referenced file. The directory key is a hash of the entire scope; reading a
different account/server/org/document cannot discover or replay another scope.

`ReplicaStore` serializes writes on the main actor. It creates immutable checkpoint
and journal files under Application Support (`dev.llun.Schrift/ReplicaDrafts`),
flushes bytes and parent directory entries, then flushes and atomically renames a
new manifest. A successful append is the boundary before an edit may be published
or sent. Any append failure must stop authoring: a Yjs transaction cannot roll back.
No projection or whole-document encoding happens inside append. Restoration verifies
the checkpoint and every retained segment before returning any content; the caller
applies checkpoint then ordered journal bytes into its own fresh-client replica.
Yjs duplicate replay is idempotent, including delete-only updates.

Files absent from the committed manifest are interrupted/unaccepted writes and are
ignored, including partial trailing files. Corrupt or missing committed files block
replay and writes; available evidence is copied into a `Recovery` directory before
a durable blocking marker is installed. Originals remain intact. Unknown future
manifest formats are retained and refused. There is no automatic corruption repair.

Compaction writes a new checkpoint for the exact current revision, switches the
manifest, then deletes only obsolete files. It retains local outbox bytes even if
their effect is already checkpointed. Only confirmation of the captured HTTP body
batch permits acknowledgment; newer edits remain pending. State-vector equality
does not confirm delete sets. The store does not send requests, set saved status,
own title retry state or use a live socket. Its bytes are backup-included, retained
on sign-out, never evicted and never logged. `ReplicaSaveAdapter.compactIfNeeded`
is the production call site: after a durable acknowledgment and after each raw
capture, it compacts once 64 journal segments are covered (acknowledged local or
integrated remote). Unsent outbox segments never count, and it never re-encodes the
document after every save. A failed compaction leaves the journal and the save intact.

`ReplicaStore.remove(for:)` is used for explicit discards (keep-server-version,
`discardPendingWork` and therefore document deletion), while `purgeCleanReplicas`
(sign-out) and `evictCleanReplicas` (LRU cap) remove only clean, synced copies.
Removal renames the whole scope folder to a `.removed` tombstone, flushes the parent,
clears the owner marker, then deletes the tombstone. An interruption leaves the intact
replica or an unreachable tombstone, never a half-deleted replica; a crash before the
marker is cleared leaves the document read-only. Quarantined replicas can be removed
explicitly via `remove(for:)`, never by purge or LRU. Sign-out purges the clean
replicas of every account and server on the device and never removes dirty, provisional,
conflicted, protected, or unreadable replicas. Only the signed-in owner's replica is removed on
explicit discard: when another account (or an unknown one) is signed in, a discard or
a landed deletion leaves that owner's replica, marker and native draft in place and
completes the rest of the delete for the current session. On a shared device B's DELETE
of A's document 404s as "already gone", and that must not destroy A's unsynced work.

**Clean-replica LRU cap.** `ReplicaAccessStore` (a small `UserDefaults` dictionary keyed
by `scope.directoryName()`, with no `ReplicaManifest` format change) records the
last-opened timestamp on every replica create and restore. After a replica is created or
a native save finishes, if total bytes across replica folders exceed 100 MB
(`ReplicaStore.defaultCleanReplicaByteLimit`), `DocumentSaveCoordinator.evictCleanNativeReplicasIfNeeded`
evicts least-recently-opened clean replicas until under the cap, clearing their ownership
markers and access timestamps. It reuses `purgeCleanNativeReplicasOnSignOut`'s exact
clean predicate and fail-closed guards (unreadable/quarantined stores → evict nothing)
and additionally protects every scope currently open in `NativeSessionRegistry`.

**Provisional IME text (PR03).** UIKit marked text that is not yet committed lives in
`provisional.json` inside the same scope folder, beside the manifest and outside it.
`ReplicaStore.writeProvisionalRecoveries` replaces the whole entry list atomically
(flushed temporary file, rename, directory flush) on every marked-text change; commit
and cancel remove the entry, and an empty list deletes the file. Each entry carries the
composition's command id, block id, text and state (`composing`, or `orphaned` when the
commit's target was deleted or replaced). It is never part of the manifest, journal or
outbox, so it is never sent, broadcast or replayed into Yjs, and nothing commits it
after a crash. `provisionalRecoveries(for:)` drops an entry whose command id is already
in the journal (a crash after the append, before the cleanup). After a relaunch the
remaining entries are offered in the editor with Insert at cursor (an ordinary durable
command), Copy and Discard. The file shares the replica's scope, backup and sign-out
policy, and `remove(for:)` deletes it with the folder. An unreadable file reads as empty
and is replaced by the next write.

**Owner marker.** `ReplicaOwnershipStore` keeps a versioned, checksummed UserDefaults
map from `origin|documentID` to the owning scope. `create` writes it before any replica
file or directory exists, so a crash leaves a marker without a replica (read-only),
never the reverse. Once marked, `DocumentSaveCoordinator.enqueue` refuses every classic
save for the document even after a successful save removed its draft, and the
document opens on the native route. `NativeEditorOpen` checks the marker
before any network: it restores the replica (read-only when the user cannot edit), and shows a
preserved-unavailable state when the replica is quarantined or missing (re-seeded; see below), the marker data
is corrupt, or the replica belongs to another account. Corrupt marker data, or a
replica directory without any marker data, answers "owned" for every document: ownership
is unknown, so no document falls back to a classic draft replay. One document has one owner; another
scope's mark is refused and its clear is a no-op.

`PendingDraftStore` now quarantines unreadable blobs before **both** mutating
operations (`save` and `remove`), retains successive distinct corruptions, and
keeps `holdsUnreadableData` sticky across healthy writes and relaunches. Explicit
`recoverQuarantinedDrafts()` succeeds only when all recovery blobs decode; it merges
by timestamp, preserves newer live edits and persists the merged store before
clearing quarantine. Failed recovery retains the hold and every blob.
`DocumentSaveCoordinator.recoverQuarantinedDrafts()` wraps it and rehydrates the
conflict holds of the recovered drafts. Profile's Files section shows "Recover
unreadable drafts" only while the hold is in force. The only startup write is the one-time
owner assignment at the first launch of the account-scoping build, which quarantines an
unreadable live blob so the blobs it records are exactly the ones retained.

The save adapter captures a verified outbox and enters the coordinator's existing
serialized slots. It validates server/config/org/account, sends the stored updates
through the existing collaboration-ydoc PATCH, joined into requests of up to
`requestByteLimit`, and acknowledges each request's updates once it confirms. Title is
attempted after the last only when the save carries an unconfirmed user rename (or a
legacy draft without `hasPendingTitleEdit`); body-only replica saves send no title PATCH.
A title-only retry after relaunch uses the persisted body acknowledgment and sends no body bytes.
A newer journal revision keeps the draft and pending state; canonical Markdown
equality alone never proves a rich revision saved. The next replay re-stamps such a
draft from the current raw revision (same scope, format and generation, a matching
shadow, a revision not ahead of the journal) and sends the newer bytes; anything else
is refused. A failed batch keeps every unconfirmed sequence for idempotent retry; the replay
compares the server's body with the confirmed part too (`confirmedMarkdown`), so a save that
failed partway is not mistaken for a co-author's edit (unless a compaction in between folded
the unsent rest into the checkpoint: then it asks). No legacy
route, live socket or Markdown diff is used. When a native save confirms cleanly,
`DocumentSaveCoordinator.finish` writes the confirmed or known server title (never an
unsent draft title) and Markdown shadow (`save.markdown`,
with `serverUpdatedAt: nil`) into `DocumentContentCacheStore` so offline Search and the
Attachments list stay up to date without an extra fetch; native ownership and
`serverUpdatedAt: nil` ensure classic never treats that entry as a newer server
baseline. Raw drafts are queued, and "Keep mine" rewrites them,
only for the remembered signed-in owner. The shadow is never caller-supplied: a
stored draft's verified shadow is re-captured, or a first capture is projected from
raw. A capture never fails for lack of a total shadow: a document Markdown cannot
spell whole (an opaque/rich block) gets a deterministic lossy shadow — the blocks
Markdown can spell, in order, and nothing for the rest (or every block's plain
text, when even that subset cannot be rendered). That shadow is only a
fingerprint, a display/search string for confirmed saves, and never sent as content or
used as a reason to drop a replica draft (the sync pass sends such a
draft's unsent outbox rather than discarding it). Because a lossy
shadow usually differs from the server's export, rule 1 (our own last push) may not recognise a
later replay of such a document, which may then say that changes made elsewhere were added
when they were the user's own. A manual retry
(`saveNow`) of a raw draft re-runs the raw capture
(`retryReplicaDraft`). A failed raw capture after "Keep mine"
reports `.failed` instead of a silent no-op.

`PendingDraft.replica` is optional-on-decode. The nine coordinator constructions now
either preserve scope/format/generation/revision/shadow provenance or explicitly hold
operations that cannot update it losslessly (pending-create migration and attachment
rewrites). Old Markdown drafts cannot be silently adopted. Classic enqueue
cannot erase raw ownership. Raw replay retains the existing title logic
and A5 guards, merges the text, and never discards raw work on a legacy discard decision or 403/404.

Component restoration replays checkpoint+journal into a fresh non-colliding client,
restores engine revision, and merges/journals fetched remote state before any display
patch is released. Remote updates do not enter the outbox. Duplicate remote replay
is idempotent while journal/engine revisions stay aligned. Failed disk persistence
freezes the mutated graph, keeps the accepted display and retains unconfirmed bytes
in memory; reopen uses the earlier durable revision.

## Native typing activation (PR02 slice B)

Typing turns on at open only when all of these hold: the server is
Docs 6, the signed-in user has `abilities.update`, the document is not a pending
create or delete, it projects fully (fully modeled with a
Markdown shadow), and there is no classic draft or queued classic save. A server document with waiting classic edits (a classic `PendingDraft`, a queued classic save,
or a checkpointed create's classic draft) opens on the read-only `.waitingClassicEdits` route
inside `NativeDocumentShellView`: the title and formatted blocks
render read-only (with selectable text and queued photos), a notice card under the title reports
waiting offline, syncing, or failed (offering Retry, Copy text, and confirmed Discard), conflicts
use the existing pill and `ConflictSheetView`, online open and reconnect kick the serialized
classic replay without blocking checkpointed-create migration, and once acknowledged the route
reopens natively from the server's Yjs state. On a pre-Docs 6 server the native surface shows
its error state instead; the classic replay still runs in the background. An unsent local create (no server id yet) whose draft
and queued photos can carry over safely converts to a native replica at the start of each replay
pass, before the create pass, and on open, so it lands on the native route; a local create whose
Markdown `MarkdownYjs` would flatten (an `.unknown` block) stays classic. Every fetched Docs 6 document
that reaches native with an account and scope — readers (`!verified`), non-typeable
documents (`!session.canType`) included, though never while `mayType` is false (a marker would make the writer that holds the document refuse its own saves) — seeds a
durable replica with the standard ownership marker and opens it read-only (no journal,
no typing, no live socket), so it restores offline on the next open and gains typing
automatically if a reader is later promoted to writer. Only a signed-out open (no
account/scope) stays in the in-memory read-only view without a replica; legacy servers,
pending local work, and local documents are unchanged.
A failed config or raw-state fetch, an unreadable fetched state
and a failed seed show the native error state with Retry; they never fall back to a
cached read-only page. An offline or unreachable open with no replica and no cached copy
shows "Go online to open this page".

- **Owned replica:** restored offline-first, with no request (read-only when the user
  cannot edit or the document is not typeable). Online, the raw server
  state is then fetched and integrated into the same durable owner (journaled before
  display). A converted Markdown response is never installed over native state.
- **No replica:** the raw state is fetched, `ReplicaStore.create` writes the marker
  and the checkpoint, and the replica is restored (with typing on only when writable,
  otherwise read-only with no journal or live socket).
- **Marker without a replica** (a crash between the marker and the first manifest):
  the marker is cleared only when no manifest, quarantine, draft
  or queued/in-flight save exists, and the unowned route then re-seeds it from the
  server (or, offline, shows the cached copy or "Go online to open this page").
  Otherwise it stays read-only.
- **Corrupt or lost marker data:** Profile's "Recover unreadable drafts" row also
  appears and rebuilds the marker from the scoped manifests on disk and the scopes
  native drafts name (it refuses while the draft store is unreadable). Folders without
  a manifest or quarantine claim nothing. A folder that is quarantined, damaged or in
  a newer format cannot name its document, so the repair writes nothing and every
  document stays read-only. Two scopes for one document resolve to the drafted one,
  then the only one with unsent edits; anything still ambiguous also writes nothing.
  A readable owner is never replaced. When the repair fails over an unreadable folder,
  the alert offers "Set aside unreadable copies": each such folder moves, bytes intact,
  to `ReplicaDraftsSetAside` beside the store (never read as a replica), then the repair
  runs again. A document whose folder was set aside follows its native draft
  (read-only) or, with none, the server; its unsynced bytes are kept but never sent.
- **A native draft owns its document** even when the marker does not name it:
  `nativeOwnership` answers its scope (another server's origin answers unreadable).
  Seeding never falls back to classic when replica data for the scope is already on
  disk (corrupt, quarantined, newer format or existing), and a native draft's or
  native save's Markdown shadow is never shown as a cached body.

**Saves.** Every persisted command arms `NativeReplicaSaveScheduler`: a 10 s trailing
interval, capped at 30 s of continuous typing. A title edit has no journal, so it flushes
after its own 1 s pause (`scheduleTitle`), which body typing never postpones. The scheduler is
shared by every tab or window on the page, so a title edit brings its own page's hand-over. It hands the
verified outbox to `enqueueReplica`, with the cached server copy as title and
baseline (a stored draft keeps its own baseline). Close and the app going inactive
or to the background flush it; if a flush's hand-over returns false (for example,
before the signed-in user id is known), it keeps the save pending and re-arms one
normal interval (floored at 1 s). Reopening a replica whose outbox has no draft (the
process ended inside the debounce) schedules it. While online and foregrounded
(initialized from the scene phase), a retryable failure on a native replica save
(5xx, timeout, 429, or a title failure after the body landed) automatically retries
through the coordinator's per-document replay with bounded exponential backoff
(2 s doubling to 60 s, respecting 429 `Retry-After`, preserved across sync passes,
offline and background, and reset on success, a new edit, sign-out, conflict,
terminal failure or delete), honouring all holds and conflicts, coalescing into another
sync pass when one is running, and cancelling (even mid-replay) on offline, background,
sign-out or delete. The native view shows the
`SaveStatusIndicator`: unsent journal bytes offer a tappable "Save" that sends them now
while online (not during a held conflict or after a failure), and read "Saved on this
device" offline; then the
coordinator's state (saving, saved, pending sync, retry). A tap retries a raw draft
through `retryReplicaDraft`, never the classic enqueue. A refused capture freezes
authoring and reports `.failed`; the journal bytes stay durable.

**Reconnect and accounts.** Coming back online integrates the fetched state again.
A native document also joins its room when the
server advertises one (PR09a): remote updates are journaled into the same replica
before they show, and local updates go out only after they are journaled. HTTP saving is
unchanged and still the durable path. A dropped socket dials again with backoff, the
background closes it and the foreground dials at once, and every handshake offers what was
typed meanwhile (PR09b). Collaborators' cursors ride that socket (PR10a) and are view state
only: never journaled, saved or undone, and gone when the socket ends. Every await in open and
integration rechecks the open's generation and the remembered signed-in user. A
change of `SessionStore.signInGeneration` closes (flushing under the account checks
`enqueueReplica` and the sender apply) and reopens a native route, where another
account's replica is preserved-unavailable. The confirming `/users/me/` of both login
flows passes its id to `signIn(serverURL:userID:)`, which remembers it before the
generation moves, so the reopen at that bump already knows the owner; the same account
re-authenticating types again. Each confirmation is also bound to the sign-in clock
captured when its cookies were handed over, and re-checks it after every await and
immediately before `signIn`: a later login's cookie write moves the clock without moving
`signInGeneration`, so an earlier confirmation still on the wire does nothing — no
sign-in, no remembered account, no cookie snapshot — and leaves the newer login to
confirm itself. A handover already overtaken sends nothing. Each confirmation also runs
on its own private cookie store (an ephemeral session seeded with the handover's cookies
whose path covers the API base, following redirects only within the server). Only
when the confirmation is still current is that store mirrored into the shared one: its
cookies, read right after `users/me/` answers (so a later `config/` answer's `Set-Cookie`,
whatever its status, never reaches it), copied with `setCookies(_:for:)`, which drops any
for another domain (and `serverCookies`, a parent-domain one the server's own cookie
shadows), and a
handover cookie the server deleted deleted there too. So a stale confirmation cannot
replace or delete a later login's live session, and the store is released with its
client. The latest login wins: a web view's announcement supersedes any earlier one
still pending, and its handover writes the cookies it captured into the shared store
only while its switch is still the pending one, so a superseded login finishing late,
in either order, writes no cookie, wipes no store, forgets no identity and sends nothing.
A login view dismantled before WebKit returns its cookies releases its switch (restoring
the pre-switch unconfirmed and launch-forget flags since no cookies changed hands, and
escalating a silent re-login to the sheet), and a capture that has not answered within
five seconds while the app is active releases it, restores those flags and fails the
sign-in as a failed confirmation does (a silent re-login escalates to the sheet; if the
app is not active when the timer fires, the timer restarts), so a lost callback cannot
block later sign-ins and saves. Re-authentication actions are also bound to their
attempt id, so a cancelled or superseded sheet mutates nothing. From the moment a web view
announces its write the cookies on hand count as unconfirmed, so a background
transition in the gap before the handover note cannot persist them or clear the
launch-forget flag. A flush while the account is unknown (the cookie-handover
bump, or a sign-out the view has not reacted to) neither fails nor freezes and leaves
the save pending, so the status keeps offering "Save"; the reopen or a status
tap under the known owner hands the outbox over. `signOut` bumps `signInGeneration` too,
so a mounted native editor closes. The login flows' confirmation (`confirmSession`)
accepts any JSON object as before: an id that is not a UUID signs in with the identity
unknown. `SignedInUserStore.epoch` moves at every
clear; Home's and Profile's `/users/me/` writers drop an answer whose epoch moved during
the request. `EditorView`'s reopen and reconnect tasks belong to `NativeEditorOpen`
(`reopen`, `refreshInBackground`), and close cancels them. The native cache refresh
also checks the open is still current and the document was not discarded before it
writes the content cache.

Still open: a total shadow for opaque/rich documents (their saves now capture a
lossy shadow, so journaled edits always send, but such a document still opens
read-only) and old Markdown-draft migration (clean-replica removal on
sign-out and offline local-create replica migration shipped in PR15 below). Since PR06c the shadow spells callouts,
toggles and page breaks as the server's Markdown export does (a callout as an emoji
paragraph, a toggle list item as a bullet, a toggle heading as a plain heading, a page
break not at all, and a toggle's paragraph children as the export's indented
continuation paragraphs), so documents holding them type and save without a spurious
conflict. Since PR11a a familiar root table is spelled as the export's own Markdown
table (cell paragraphs and hard breaks as `\` + newline), so a document with one types too;
an unfamiliar table, media, math, columns and diagrams still have no shadow and open
read-only. Since PR11b a styled merged cell is spelled as BlockNote reads it, and a table a
concurrent structure change left uneven is spelled as the web's repair will leave it, so a save
in between still has a shadow. Since PR11c a table larger than 1,000 cells still has no shadow
(its document stays read-only natively) but its viewer reads it whole; pasted cells are written
as the web writes them, so they save like any other edit. Since PR12a a familiar root column
group is spelled as the export spells it (each column's blocks as root blocks, column after
column, lists restarting at each column), so a document with one types too; a group holding a
block without a shadow (math, a diagram) keeps its document read-only. Since PR13a a root (or
column-root) media block without children is spelled as the export spells it (images and videos
as `![name](url)` or a `<figure>` with a caption, audio as `<audio>` HTML, files and hidden
previews as a link and a caption paragraph, a PDF preview and a peer's `uploadLoader` as nothing),
so documents with media type too; a media block below the root keeps the classic image line or
none. Since PR13b every native upload, online or offline, is queued first on the same sidecar
(`PendingAttachmentStore`): a record whose `native` target names the document's replica scope, the
media block and the slot (kind and url) the upload started from, with the prepared bytes beside it
(backup-included, owner-scoped like a classic photo). The coordinator's native run checks the slot
through a **headless lease** of the replica (`NativeSessionRegistry.commitMedia`: a surface on the
open editor's replica, or one restored for it), uploads, checkpoints the answered URL on the record,
then commits `.mediaProps([name, url], expecting: slot)` and hands the save over; a slot that
changed (block deleted, retyped or filled) drops the record and its bytes, so an upload lands after
its editor closed or after a relaunch, never twice (a checkpointed record only commits; a commit
that landed before the record went is refused by its own slot). The classic pass skips native
records (no Markdown names them) and runs native ones after every classic one. The lease finds
the block anywhere in the document (a block moved into a column group after it was picked, or one
nested under a column's paragraph, included; it walks block structure only, and a block it finds
but cannot address, or a search cut by depth, waits rather than drops), writes a closed document only through the editor open's typing gate (no pending create or delete, no classic draft, and `abilities.update` asked
of the server once; a reader answer, the editor's included, a 403, an API 404, or an answer naming
another document is a denial remembered per scope, while a missing route — an HTML 404 from a
proxy during a rollout — or an unreadable body, a timeout, a 5xx, offline or an expired session is
no answer at all (`DocumentAbilityAnswer`, shared with the editor open) and never makes a writer a
reader; offline only the account's own Home lists can allow it; the gate runs before every commit,
and a denial makes an open editor read-only too and keeps it off the live socket, and lifting it
never dials a socket for a surface that stays read-only (it recovers on reopen)),
never leaves its scheduler as the editor's, and re-checks every URL, a
checkpoint read back from disk included, right before the commit; stored bytes over the picker's
limit fail unread. Every save (native and classic, body and title) runs bound to the sign-in
generation it started in: a cookie handover meanwhile sends nothing more and leaves the save
pending. An upload that fails offline, or on an expired session, waits for the next pass
(reconnect, foreground, launch); a rejection, a 413 or a transient failure while online marks the record failed, answered from the inspector
(Retry or Discard). Deleting the document or keeping the server version drops the signed-in account's records for it
(another account's stay); a record waiting for a later pass says so on its card.
Existing server-document Markdown drafts sync through the classic replay while rendering
read-only inside `NativeDocumentShellView` (`.waitingClassicEdits`),
then transition to the editable native page seeded from the server's Yjs state once acknowledged.
An unsent local create whose draft and queued
photos can carry over safely converts to a native replica (cached Docs 6 org); a local
create whose photos cannot carry over safely, or whose Markdown `MarkdownYjs` would flatten,
stays classic and syncs through the classic replay.

### Native shell persistence, conflict resolution, local-create migration, and sign-out purge (PR15)

- **Native title saves (`batch == nil`).** Authoritative `title` lives on `EditorViewModel`;
  editing the shared `EditorDocumentHeader` title on a native-owned document updates
  `viewModel.title`, marks `hasPendingNativeTitleEdit`, and schedules
  `NativeReplicaSaveScheduler`, which passes `nativeEnqueueInputs` (`titleEdited: true`) to
  `enqueueReplica`. The rename flag is persisted as `PendingDraft.hasPendingTitleEdit` (optional
  on decode so older drafts without it still send their title) and stays sticky across later
  body-only edits, coalesced saves, half-landed retries, relaunches, and conflict holds until a
  title PATCH succeeds. Body-only replica saves pass `titleEdited: false`, send no title PATCH,
  skip title-conflict checks on replay, and never claim an unsent draft title in
  `knownServerTitles` or `DocumentContentCacheStore`. When the journal outbox is empty,
  `ReplicaSaveAdapter.prepare` produces a verified `ReplicaSaveRequest` with `batch == nil`,
  allowing `DocumentSaveCoordinator` to PATCH the title with half-land and baseline protection
  without touching body bytes.
- **Native conflict resolution.** `.native` and `.preservedUnavailable` routes surface the
  conflict pill and `ConflictSheetView` via `NativeDocumentShellView`. **"Keep my version"**
  flushes pending saves (`nativeOpen.flushPendingSave()`), ensures a `ReplicaSaveRequest` is
  parked when outbox bytes exist, and calls `saveCoordinator.resolveConflictKeepingLocal(documentID:)`.
  **"Keep the server version"** first fetches the server's content and collaboration state;
  only once both arrive does it close the mounted native session, call
  `saveCoordinator.resolveConflictKeepingServer(documentID:)` (discarding the replica) and seed
  the fetched state. A 404/403 counts as the page being gone only when Django confirms it (see
  the 404/403 paragraph); otherwise the conflict, local text and replica stay and the retryable
  refresh error shows.
- **Offline local-create seeding & `migrateNativeCreatedDocument`.** `ServerConfigEndpoints`
  persists per-origin Docs 6 capabilities (`usesCollaborationYDocServer`, `collaborationOrg`).
  When the Docs 6 org is known,
  `createLocalDocument` seeds an empty native replica under `localScope` (`documentID: record.localID`)
  alongside a `PendingDraft` carrying `ReplicaDraftReference`. `NativeEditorOpen.canOpen` admits
  local documents and `consumeNativeNewDocumentEntryIfNeeded` opens online new documents/subpages in Editing
  mode with title focus; `enqueueReplica` parks local-document saves under `pendingCreates`
  without transmitting `localID` over HTTP or WebSocket. When the `POST` returns `serverID`,
  `migrateNativeCreatedDocument` verifies `record.ownerUserID`, copies `localScope` → `serverScope`
  in `ReplicaStore` (preserving generation, revision, checkpoint, journal, outbox, and provisional
  entries), marks `serverScope` ownership, writes the `serverID` `PendingDraft` before removing
  the `localID` draft and `localScope` replica, re-keys child `PendingDocumentCreate.parentID` and
  `PendingAttachment.documentID`, and then enqueues or holds on conflict. With no cached
  Docs 6 config there is no org to seed, so the create affordances mint nothing:
  offline or under an unsent parent they show `create.needs_online`, and a failed POST keeps its own
  error (`reviveAsLocalDocument` is exempt: it
  must never drop content).
- **Offline Docs-6 open with no replica.** When the cached server config is
  Docs 6, `nativeOwnership == .none`, and `storedDraft == nil`, an offline open has no
  replica to restore: with a cached body it shows the read-only `.offlineCached` page, and
  with none it shows `.unavailable(.offlineNeverOpened)` ("Go online to open this page")
  until the online raw Yjs fetch succeeds. Existing classic `PendingDraft`s open on the
  read-only `.waitingClassicEdits` route and replay. Delayed `formattedContent` refreshes
  never clobber an active native route's edited title or state.
- **Clean-replica sign-out purge & backup exclusion.** After `nativeSessions.drainAll()` and
  `closeAll()` in `RootView.onSignOut`, `saveCoordinator.purgeCleanNativeReplicasOnSignOut()`
  calls `ReplicaStore.purgeCleanReplicas(keepingDocumentIDs:)`, removing, for every account and
  server, only valid folders that have an empty outbox, empty
  `provisional.json`, and no draft, pending create/delete, queued/in-flight save, pending
  attachment, or conflict. Dirty, provisional, conflicted, and quarantined/unreadable replicas
  stay on disk untouched. `ReplicaStore` marks clean acknowledged/seeded replicas
  `isExcludedFromBackup = true` and flips `isExcludedFromBackup = false` before any local append
  or provisional write.

> **Amendment (2026-07-03):** the document **lists** (Home, the editor's
> Subpages section, and the Shared tab) now follow this same
> seed-synchronously / revalidate-silently pattern via `DocumentCacheStore`
> and the new `DocumentChildrenCacheStore`. (The separate in-editor "Pages"
> document-tree panel that once shared this cache was since removed — see the
> `DocTreePanel` note below; subpages are reached through the reading canvas.)
> This supersedes the "No caching of the subpage list" non-goal and the
> §Subpages deferral below: sub-page lists are cached in
> `DocumentChildrenCacheStore` (restored synchronously in `load()`, written
> through on every successful fetch/create, purged on delete/404/403), and
> `subpages == nil` now means "no fetched *or cached* knowledge". Both stores are
> bound to one server (`client.serverOrigin`, as the content cache is): a list is
> one stored value holding its rows with the server it was fetched from, its account
> stamp and (shared with me) the server's total, so no torn write can pair one
> server's rows with another's stamp; the sub-page lists keep one blob per server, so
> the same parent id on two servers is never shared, and a store's first write drops
> every other server's blob (only the server in use keeps lists, as on Home). A list
> from another server, or one cached by an earlier build (separate values, or the
> shared sub-page blob), reads as never cached, is dropped, and is replaced by this
> server's next fetch. Nothing unsent lives in them: local rows are merged from the pending
> stores at read time.
>
> **Amendment (2026-07-04):** a `.sessionExpired` revalidation failure is still
> transient for the cache (kept, readable), but the shared API client's
> `onSessionExpired` hook now also presents the app-level re-login sheet; the
> editor itself is unchanged and recovers on its next refresh or save.
>
> **Amendment (2026-07-08):** the "never swap clean content on a passive open"
> rule below is **withdrawn**. It made a document edited on the web show its new
> **title** (applied silently) while still rendering the cached **body**, which
> reads as "remote edits never arrive". A **clean** copy — not dirty, no pending
> save, and no open editing session — now has the fetched body **installed
> directly** on every revalidation, passive or explicit; passive `load()` and
> pull-to-refresh apply identical content rules and differ only in whether a
> failure is surfaced. The **"Updated" banner** survives for the case where
> swapping is destructive: a revalidation landing while an **editing session**
> holds the caret stashes the body and offers it once editing ends.
> Independently, `displaySource` no longer stays pinned at `.pendingSave` after
> the save it named settled — that stranded the screen so *no* later
> revalidation or pull-to-refresh could ever apply server content.
> Two safeguards landed with it, each after review found it could destroy
> content: a **stored draft is unsaved work regardless of `displaySource`** (a
> mid-session save failure leaves `.clean` on screen with the draft behind it),
> and a response to a fetch that **raced one of our own saves** is never
> installed or cached (the server may answer it from the pre-save state, and the
> next full-overwrite save would push that resurrected body back).
>
> **Amendment (2026-08-01): offline editing is now supported, and the
> "offline is read-only" non-goal below is withdrawn for *editing*.** The
> premise that non-goal rested on — "never a path that produces edits which
> cannot save" — was true when it was written and has not been true since the
> draft-sync work landed: `enqueue` persists the draft **before** it attempts
> the PATCH, a transport failure classifies to `.pendingSync` rather than
> `.failed`, and `syncPendingDrafts` replays on the reconnect edge, on
> foreground, and at launch, reconciled by `draftSyncDecision`. The native route
> adds the durable replica on top: a document with one types offline and saves
> through the coordinator when the network returns. **Within the editor's
> surfaces the dividing line is whether the action POSTs**, and it cuts through
> the editing surface itself: every block transformation is a local edit the
> replica or the draft pipeline queues, while **inserting a photo** uploads a
> multipart attachment — (**superseded** for photos: a photo now queues offline
> — see "A photo queued on this device". Only File, behind the bar's Attach
> button and `.insertAttachment` in the slash menu, is still withheld.) Offline **creation** was out of scope in *this* change — the "Add a subpage"
> buttons (the Subpages row and the Pages-drawer footer of that name) stayed gated here — and is **superseded**: it
> landed 2026-08-02, and those buttons now fall back to a local document rather than
> gating on `isOffline` (with no saved server setup they create nothing:
> "Add a subpage" offline, or any create under an unsent parent, shows `create.needs_online`, and a failed
> POST keeps its own error). See "Documents created on this device". That rule describes the
> editor, **not the whole app**: Home's `+` now creates locally when the network cannot take the POST, and
> the Options sheet's local actions remain reachable offline. Share is now hidden
> in the toolbar and Options, and Version history and a server document's Move are disabled with an explanation.
> `OnlineAvailability` combines Work Offline and the current network path for
> these controls and Home's search surfaces, independent of Home's last fetch.
> **Search now works offline** (2026-11-01): the pushed Search screen matches the
> documents cached on the device — Home's account-stamped lists, the cached sub-pages
> of those documents and, for body text, their cached content — before and without the
> server, then merges the server's rows in when they arrive. Offline it makes no
> request and says its results are from this device only. The regular-width sidebar's
> inline field does the same (`HomeViewModel.searchOnDevice`): offline it answers from
> that same on-device set, keeps the same account scoping and says so under the field.
> Work Offline still does **not** hold saves: the write-ahead draft and conflict
> checks remain the durability guarantee. Reads are withheld; save/replay behavior
> is unchanged. A satisfied network path does not promise a usable server, so
> server, authentication and permission errors retain their existing handling.
> Switching offline stops loading without clearing an earlier server/authentication
> error; reconnect retries the read without erasing unrelated action or save errors.
>
> Worth knowing about the durability posture this shifts: full document bodies
> now sit in `PendingDraftStore` for whole offline sessions rather than the
> occasional mid-session drop, and that store is deliberately **backup-included**
> (unlike `DocumentContentCacheStore`, which is backup-excluded and cleared on
> sign-out). The decision predates this change; the exposure profile is what
> moved.

Date: 2026-07-03
Status: Implemented (shipped 2026-07-03, PR #36; rev 2 — revised the same day
after a multi-agent review of the draft against the codebase; 24 confirmed
findings folded in)

## Summary

Make an already-opened document appear **instantly** with no loading UI, by
persisting its content in a local, on-disk cache. When a cached document is
opened, its content renders immediately from the cache and the server copy is
revalidated **in the background** (stale-while-revalidate). Only a document that
has never been loaded on this device still shows a loading spinner. A
**"Synced X ago"** caption under the title reflects when the local copy last
matched the server and updates live as syncs complete. When a background
revalidation finds a newer server copy while the user is viewing **clean**
content, the fresh body is **installed directly**: there is
no local work to protect, so remote edits simply appear. A revalidation that lands
while the native editor holds unsaved work caches the body silently and leaves the
edits untouched; the next save merges into a diverged server (see *Conflict hold*).

As a direct consequence, previously-opened documents become **readable offline**
for the first time, and the editor's offline chrome is gated on an actual local
copy existing. (They are now **editable** offline too — see the 2026-08-01
amendment above; when this was written, editing offline was still blocked.)

## Goals

- A document that has been loaded at least once (and not since evicted from the
  cache) opens **with content already on screen** — no `ProgressView`, no
  perceptible load.
- Only a document with no local copy shows a loading indicator.
- Keep the content current: revalidate against the server in the background on
  open, and surface a newer server copy without disrupting the user.
- Surface a fetch failure rather than swallowing it, with a retry on the native
  open route.
- Show, under the title, the time the local copy last synced to the server, and
  update it live when a sync completes.
- Read previously-opened documents offline (natural consequence of the cache).
- Correct the editor's offline messaging so it only claims a device copy when one
  exists.

## Non-goals

- ~~**Offline *creation***~~ — **withdrawn 2026-08-02.** The premise (a document with
  no server id has nothing for the draft pipeline to PATCH) was answered by giving such
  a document a client-minted id, a record, and a replay that POSTs it and migrates the
  draft onto the real id. Home's `+` and "Add a subpage" (the Subpages row and the drawer's
  footer) all create locally when the network cannot take the POST (with no saved server setup they create nothing: Home's `+` and "Add a subpage"
  offline, or any create under an unsent parent, show `create.needs_online`, and a failed POST keeps
  its own error). The last gate — the *parent*
  being unsynced — went on **2026-08-06**: the replay now orders two dependent creates,
  so a sub-page can be created under a document this device has also not sent yet, to any
  depth. See "Documents created on this device" below.
- ~~**Offline editing / sync queue**~~ — **withdrawn 2026-08-01** (see the
  amendment at the top). Editing a previously-opened document offline is
  supported: the edit is written to `PendingDraftStore` before any network
  attempt, parks at `.pendingSync`, and replays on reconnect/foreground/launch
  through the same conflict-checked funnel every other queued draft uses. The
  original rationale — "never a path that produces edits which cannot save" —
  is preserved, not abandoned: the edits *can* save, just later.
- **Docs 6 servers save incrementally, below the coordinator.** Docs 6 removed
  `PATCH documents/{id}/content/`; `saveDocumentContent` then GETs the collaboration
  server's state, diffs the editor's markdown against it and PATCHes only the
  difference (or nothing) — see `docs/architecture.md`, "Editing & save mechanism".
  Nothing in this document changes: the coordinator still hands `saveDocumentContent`
  the full markdown, the half-land contract (throws ⇒ body unconfirmed, non-nil ⇒ body
  landed and only the title failed) is identical, and every draft/baseline/conflict
  rule applies as written. The written content is still exactly the markdown. **It is
  not a merge of co-author edits:** the save diffs the editor's whole document against
  the server's state at save time, so a concurrent edit survives only if it lands
  inside the GET→PATCH window; an edit a co-author made to a block after this user
  loaded the document is reverted by the save unless the draft/conflict rules
  (`draftSyncDecision`, keyed on `updated_at`) catch it first. Those rules need Docs 6
  to bump the document's `updated_at` when the collaboration server stores content,
  which upstream's UPGRADE.md says happens only when the collaboration server is
  configured with `YHUB_JWT_PRIVATE_KEY` — without it `updated_at` stops following
  editor edits and the conflict check goes blind, so it is a **deployment
  requirement**. Only blocks the alignment can anchor are left untouched (unchanged
  non-opaque blocks, plus `unknownNode:*` and document-link blocks), and so is every
  server block the markdown cannot spell that the user did not touch — a table, a
  callout, a toggle, a video, a coloured paragraph, a PDF preview or page break
  (`BlockNotePreservation`, which recognises each one's markdown shadow and puts the
  original back). An untouched nested list item is kept too when the
  server still holds it as the base did (same text, tree of nodes and expressible props,
  at the same base position). Rebuilt from markdown: one the user edited (re-indented,
  ticked, re-worded, moved); every one when the save has no recorded base; one whose
  text, tree or expressible props a co-author changed since the base; and one whose
  subtree holds no text. Docs 6's `updated_at` lags content (yhub's ~10 s compaction) and
  moves on the app's own title PATCH, so the date rule can miss a co-author's very fresh
  edit — see `docs/architecture.md`. A server
  state the app cannot safely
  diff (undecodable, incomplete, non-canonical) fails the save as `.decoding` — not
  retryable, so it lands on `.failed` with the draft kept, never on a guess.
- No live cursors on the classic replay path. Its saves remain full-overwrite / last-write-wins. The native
  editor's live collaboration is its own socket and save path (see
  `docs/architecture.md`); a document with a recorded conflict, `.pendingSync` state,
  stored draft, or pending save never enters live editing.
- Revalidation runs **on open and on explicit pull-to-refresh only** — no
  periodic or background-timer revalidation.
- No caching of the subpage list (deferred; see "Subpages" below).
- No change to the Yjs save encoder, the networking primitives, CSRF handling, or
  auth.

## Background: how loading & offline work today

*(Pre-2026-07-03 baseline, retained for the rationale that follows. Every "currently"
and "today" in this section describes the code as it stood before the content cache
landed, and its line references are long dead: offline **reading** shipped 2026-07-03
and offline **editing** 2026-08-01 — see the amendments at the top. In particular, the
read-only claim below is the rule the 2026-08-01 amendment withdraws.)*

- `EditorViewModel.load()` sets `isLoading = true` and **unconditionally** fetches
  `GET /documents/{id}/formatted-content/?content_format=markdown`
  (`EditorViewModel.swift:99–136`). There is no local content source; every open
  is a network round-trip behind a `ProgressView()` (`EditorView.swift:67`).
  `load()` is invoked from `.task {}` (`EditorView.swift:97–99`) **and from
  pull-to-refresh** (`.refreshable { await viewModel.load() }`,
  `EditorView.swift:204–206`), and `.task` re-fires when popping back from a
  pushed subpage — so the load path is already re-entrant in practice.
- On fetch failure the `catch` sets
  `"Couldn't load this document. Pull to refresh to try again."` So opening any
  document offline currently **fails with an error** and shows no content.
- Local drafts do **not** help offline: the pending-save / stored-draft branch is
  *inside* the `do` block, consulted only **after** a successful fetch
  (`EditorViewModel.swift:111–118`, gated behind the `try await` on line 103). If
  the fetch throws, the draft is never shown. When the fetch succeeds, the stored
  draft is only trusted if
  `formatted.updatedAt <= draft.updatedAt + pendingDraftClockTolerance` (120 s,
  `EditorViewModel.swift:114–115`): **when the server copy is newer beyond
  tolerance, today's code shows the server content and ignores the stale draft**
  — a deliberate server-wins rule (documented in `PendingDraftStore.swift`) that
  this design must preserve.
- `DocumentCacheStore` (`Features/Home/DocumentCacheStore.swift`) caches document
  **metadata** (full `Document` values, including the server `updatedAt`) for the
  Home list only — never content.
- `isOffline` in the editor is **not** merely cosmetic: it shows the
  `OfflineBanner` "Editing the copy saved on this device" (`EditorView.swift:54`),
  changes the header subtitle to "Saved on this device" (`EditorView.swift:237`),
  **and puts the reading surface into read-only mode** — the tap-to-edit gesture
  is guarded off (`EditorView.swift:189`) and "Start writing" is hidden
  (`EditorView.swift:215–221`). What it does *not* do is give `load()` a local
  content source, so the banner's "Editing the copy saved on this device"
  over-promises twice: there is no copy, and there is no editing.
- The header subtitle line under the title currently hard-codes
  `isOffline ? "Saved on this device" : "Edited just now"` — a placeholder, not a
  real status.

## Architecture

Follows existing conventions: a new synchronous, non-throwing `*Store` for the
cache, following the repo's persistence-store conventions (`final class`, `try?`
reads returning safe defaults, injected seams, never throws to callers); new
state and intent methods on the `@MainActor @Observable` `EditorViewModel`; a
revalidation phase awaited as the **structured tail of `load()`/`refresh()`** —
no unstructured `Task {}`; small `EditorView` chrome changes; and a cache write
from `DocumentSaveCoordinator` on save success. The store does file I/O and — like
`DocumentCacheStore` and `PendingDraftStore` — is a plain non-`Sendable`
`final class` confined to its `@MainActor` callers (`EditorViewModel`,
`DocumentSaveCoordinator`, and the root sign-out flow — §6); do not mark it
`Sendable` or call it from off-main tasks (eviction-index updates are
read-modify-write). "Side-effect-free" purity
belongs only to the extracted helpers (eviction selection, caption formatter);
the async boundary stays at the networking layer.

### 1. New store: `DocumentContentCacheStore`

New file `Editor/DocumentContentCacheStore.swift` in the `SchriftCore` package. Persists one
cache entry per document:

```swift
struct CachedDocumentContent: Codable, Equatable, Sendable {
    let documentID: UUID
    let title: String?
    let markdown: String
    let syncedAt: Date          // client wall-clock of the fetch/save (eviction only)
    let serverUpdatedAt: Date?  // server updated_at when fetched; nil after a void save
}
```

> **Revised (offline-editing stack):** `serverUpdatedAt` was added when offline
> editing with conflict detection began. The original objection to a server
> timestamp was **clock-mixing** — comparing a stored server clock against the
> client clock. That objection does not apply to a *server-clock-to-server-clock*
> comparison, which is exactly what the draft baseline
> (`DraftBaseline`/`draftSyncDecision`) needs. So the field is a **truthful server
> `updated_at` when the entry came from a fetch, and nil after a void save** (the
> save PATCHes return no timestamp — see §3); `syncedAt` remains the
> client-clock value used only for eviction ordering. It is Optional, so entries
> written by earlier builds decode as nil. The banner is still driven by content
> equality, never by this field.

Design decisions:

- **File-based, not UserDefaults.** Content bodies can be large; UserDefaults
  loads its entire plist into memory. Store one JSON file per document in a
  dedicated directory under Application Support, one folder per account and server
  (`.../Application Support/dev.llun.Schrift/ContentCache/<user id>/<server>/<uuid>.json`, ids
  lowercased, the server a SHA-256 hex digest of its `siteOrigin`, so any origin fits the 255-byte
  file-name limit). Application Support (not Caches) so the copy is durable and not silently
  reclaimed by the OS — "keep local" means it survives.
- **Account- and server-scoped.** The folder is resolved from `SignedInUserStore` on every call,
  so an instance built before an account change (the coordinator, a screen that stays
  alive across the re-login sheet) reads and writes the new account's folder and never
  the previous one's, and an account change wipes nothing. With no account known
  (signed out, or a login handover `/users/me/` has not confirmed) it reads nothing
  and writes nothing. Bodies an earlier build kept flat in `ContentCache/` are moved
  into the account signed in at the first launch of this build
  (`moveEarlierBodiesIntoAccountFolder`, from `SchriftApp.init`, behind a flag set once
  `ContentCache/` was listed, or is absent, and every body moved or deleted), or deleted when
  none is known — they are re-downloadable. That includes a first launch with a
  pending login handover: the account is forgotten before the move, so its flat bodies are
  deleted and re-download. The server is the one the store
  is bound to (`client.serverOrigin`, as drafts are; a store bound to none reads and writes
  nothing), so a page id cached on one server is never shown, even read-only, for the same
  id and account on another, and the two keep separate entries. Bodies cached before servers
  were recorded are filed at launch (`moveEarlierBodiesIntoServerFolders`, after the drafts' own
  server assignment) under the server the account's own unsent work on that page names: a
  draft, queued deletion, create, photo or native replica with unsent edits. A queued deletion
  decides when it names one (its undo revives the page from that body; a draft on another
  server holds its own text); other work on two servers decides nothing. The signed-in
  account gets no fallback to the stored server: one account id can exist on two servers, and
  a body cached on one must not be shown on the other. A body follows its work's recorded server,
  and an earlier draft's server may itself have been inferred at launch (the signed-in account's
  and ownerless drafts get the last confirmed server; see the drafts' server assignment below),
  so when two servers share an account and page id a body can follow that inference. The rest are deleted to re-download,
  except one unsent work still names (or might: a pending store or replica folder that does
  not read, or a replica root that cannot be listed), which is kept loose in the account folder and shown nowhere until a sign-in, a
  `/users/me/` or a draft repair that files that account's drafts also files it
  (`fileLooseBodies`: only bodies whose unsent work now names that server; where the server
  already caches the page, the copy written later is kept). The run's flag is set
  only when every file was listed and moved, deleted or kept because readable unsent work names
  it, so a failure, or a body kept while a pending store or replica folder does not read, retries
  at the next launch.
  A queued deletion's undo still relies on the cached body, which a failed move or eviction can
  remove, as before servers were recorded. A body fetched or saved under
  one sign-in is written only while that sign-in is still in front of us
  (`save(_:during:)`), so a late response reaches neither another account's folder nor a
  folder a sign-out wiped. A view model that outlives a re-login (Attachments) asks for the
  reader on every load and drops a read that began under another account.
- **Not SQLite or Core Data** (considered and rejected). The access pattern is a
  pure key-value store — whole-blob reads, single `@MainActor`
  writer — which a directory of files already is, with no schema/migration
  machinery. Core Data/SwiftData would add a managed model artifact (touching
  `project.yml`/XcodeGen) and context machinery that clashes with the repo's
  plain-synchronous-store idiom; raw `SQLite3` (the only wrapper-free option
  under the zero-dependency rule) means hand-rolled C-API boilerplate to guard
  50 rows. Revisit as raw SQLite + FTS5 only if offline full-text search,
  partial/structured queries, or a much larger entry count ever become goals —
  migrating this small store later is cheap (the store API is
  storage-agnostic). Note the flip conditions precisely: plain **offline
  editing** (queue full-doc drafts, retry online) does *not* change the storage
  picture — it is policy on the existing draft/coordinator layering plus a
  conflict UX. **Block-level/incremental CRDT sync** does: per-doc Yjs update
  logs, state vectors, and pending-update queues need transactional multi-row
  writes, where SQLite is the right tool — but that feature's dominant cost is
  a bidirectional Yjs implementation (decode + merge; today's `Yjs/` in the package is a
  write-only encoder), not storage, and its schema shares nothing with this
  cache, so adopting SQLite early would pre-build nothing.
- **Stateless.** The store holds **no in-memory state** — the eviction index is
  derived from disk on every operation (like the existing UserDefaults-backed
  stores re-read their backing store per call), so independently-constructed
  instances writing the same directory stay consistent. All call sites are
  `@MainActor`, so synchronous operations never interleave. This is what makes
  production-default construction at each injection site safe (§5).
- Conventional seams: `init(directory:root:userDefaults:fileManager:limit:)` — tests
  inject a temp `directory` (one pinned folder, no account) or a temp `root` with the
  `userDefaults` their `SignedInUserStore` reads. All reads use `try?` and return
  safe defaults; the store never throws to callers.
- **Eviction:** keep the N most-recently-synced documents (start at **50**, downloaded pages aside),
  evict the oldest by `syncedAt`. Per the repo's persistence conventions, the
  selection logic is a **top-level pure free function** over `Equatable` values
  (mirroring `addingRecentServer`/`addingRecentSearch`):

  ```swift
  struct ContentCacheIndexEntry: Equatable { let id: UUID; let syncedAt: Date }
  func contentCacheEvictions(index: [ContentCacheIndexEntry], limit: Int) -> [UUID]
  ```

  The store applies it after each `save(_:)` within that account's folder by deleting
  the returned IDs' files. The index's `syncedAt` values come from the files' **modification
  dates** (`contentModificationDateKey` resource values) — every path that bumps
  an entry's `syncedAt` rewrites its file at that same moment, so mtime tracks
  `syncedAt` and building the index never requires reading or decoding file
  contents. Eviction removes content-cache entries **only** — it never touches
  `PendingDraftStore`, so a stranded draft keeps an evicted document readable
  and recoverable.

API:

```swift
final class DocumentContentCacheStore {
    init(directory: URL? = nil,                                    // pinned folder (tests)
         root: URL = <Application Support>/dev.llun.Schrift/ContentCache,
         serverOrigin: String? = nil,                              // nil: reads and writes nothing
         userDefaults: UserDefaults = .standard, fileManager: FileManager = .default, limit: Int = 50)
    func content(for documentID: UUID) -> CachedDocumentContent?   // synchronous, signed-in account
    func save(_ entry: CachedDocumentContent)                      // + evict
    func remove(documentID: UUID)                                  // delete flow, 404/403 revalidate
    func removeAll()                                               // sign-out: every account's
    func fileLooseBodies(of owner: UUID, replicaStore: ReplicaStore? = nil)  // beside assignServerToDraftsOf
}
```

This store is the single source of truth for **whether a local clean copy exists
to display**. (Not for "was this ever loaded" — eviction breaks that equivalence;
see the caption precedence in §4.)

#### Privacy & data lifecycle

- Cache entries contain **full user document text**. They must never be logged,
  printed, or interpolated into error messages or debug output — the existing
  no-sensitive-logging rule extends to this store.
- Files keep **default iOS data protection**
  (`NSFileProtectionCompleteUntilFirstUserAuthentication`), matching the
  UserDefaults-backed stores. Never weaken protection.
- **Excluded from backups**: the `ContentCache` root and every server folder are marked
  `isExcludedFromBackup`; the account folders between them are covered by the root's mark. Cached content is re-downloadable from the server, so
  full document bodies from a private self-hosted instance should not flow into
  iCloud/device backups; unsaved work is still covered by `PendingDraftStore`,
  which backs up as today.
- **Sign-out clears the cache**, every account's folder: the sign-out flow calls
  `removeAll()` (§6). The pre-existing `DocumentCacheStore` (metadata) and
  `PendingDraftStore` (unsaved work) are retained across sign-out — a recorded
  decision, not an accident. Drafts are account-scoped instead (see
  [Drafts belong to an account](#drafts-belong-to-an-account)).

### Download all pages

Profile → Offline can put every page and subpage the account can see on the device.
`OfflineDownloader` (owned by `MainTabView`) lists the account's top pages (`documents/?ordering=created_at`, so edits landing mid-listing cannot shift rows between pages), asks
`children/` (in server `path` order, with no `ordering`) for each page that has some, then fetches the Markdown of every page that is new or
whose `updated_at` is later than its cached copy's. **Update** is the same run again, so it
fetches only what changed. Text only: pictures come from `ImageCacheStore` as before.

- **Bodies are ordinary content-cache entries**, so opening, the offline marks, search, the
  backup exclusion and the sign-out wipe need nothing new. `OfflineLibrary` (`library.offline`,
  in the same account and server folder) keeps the rows, the state and the last finish. Its pages
  are exempt from the store's 50-entry limit; a page an update no longer lists, that
  answers 403/404 or that was deleted in the app goes to `dropped` with its subpages. Their bodies
  and clean replicas are purged at once, or, when a page is open or has unsent work, the next time
  the app or the connection comes or goes or Profile opens. A page deleted or moved in the app
  while the pages are being listed starts the listing over.
- **The library is a source of rows as well.** Search matches its pages, the `[[` and slash
  "Link a page" pickers and page-link chip titles include its pages after fresher subpages,
  list rows and cached children, and the Subpages row, the Pages drawer and a tapped page link
  fall back to it when nothing fresher is on the device.
- **A page opened here before keeps its replica, which moves first.** Offline the replica is what
  shows, and the next edit's baseline comes from the cached body. A cached body newer than the
  replica would hide a web edit from the conflict check, so the server state is merged into the
  clean replica through a lease of the registry and only then is the body cached. A page with
  unsent work, or open on screen, is left alone.
- **One request a second**, list pages and replica states included. The server allows 80 a minute
  for the whole app. A 429 is waited out.
- **It pauses** in the background, offline, under Work Offline, when the session ends and after
  three failures in a row, and goes on where it stopped (also after a relaunch) until the user
  taps Stop; after failures it tries again a minute later. A single page the server cannot send is skipped and counted.
- **Mobile data and Low Data Mode are asked about first**, and the answer lasts for that
  download. Moving to such a network midway without an answer pauses it.

### 2. Open flow: the native route and the content cache

`EditorView`'s `.task` hands the open to `NativeEditorOpen`, which selects one route
and keeps it for the life of the screen: `.native` (an owned replica restored
offline-first, or the fetched server state seeded into a new one), `.waitingClassicEdits`
(a classic draft, queued classic save or checkpointed create, rendered read-only until it
replays), `.readOnly(.offlineCached)` (offline with a cached body and no replica),
`.readOnly(.pendingDelete)`, `.unavailable(...)` (a failed or unreadable fetch, a failed
seed, or a page never opened on this device) and `.preservedUnavailable` (the marker
names a replica that is missing or unreadable). There is no classic editing canvas to
fall back to.

The content cache is no longer the display source for an editable screen; it is the
**read-only** source and the native baseline's seed:

- `.readOnly(.offlineCached)` renders the cached body, and `hasLocalCopy`/`lastSyncedAt`
  come from the entry.
- A native open seeds `nativeServerBaseline` from the cached entry when it has no draft
  of its own, so the first save has a baseline to compare against.
- `refreshOfflineCacheForNativeReader` fetches `formatted-content` for a native reader,
  passes it through the leaf-nesting overlay, and writes it with `cacheServerCopy`; it
  never touches the on-screen replica, and it refuses while a save is in flight, a save
  is parked, the document is discarded or pending delete, or the open is no longer
  current. `applyNativeServerContent` advances the baseline and the clean title only
  when no local work protects an earlier ancestor.
- A save success writes the just-saved markdown and title with `syncedAt = now` (§3).

A definitive 404/403 (`becomeUnavailable`) purges the content and children caches,
suppresses the in-flight save's write-through, and shows the terminal state; a queued
deletion latches `isDocumentDiscarded` instead and keeps the caches for the undo. Opening a
page — with no saved copy, restoring a replica (a reconnect too), or the `formatted-content`
read after either — that the server answers 404/403 about the page closes the native session,
deletes a clean replica and its owner marker (`removeCleanNativeReplica`, the eviction
predicate and guards), and only then shows the classic terminal state, which purges the same
caches (its body, its subpage list and its row in every cached parent list): "no longer
available" over an empty page, subpage rows cleared and not listed again, no Retry
(`.unavailable(.noLongerAvailable)`; a later open that lands anywhere else discharges it). A refusal from the
collaboration server or `formatted-content` is not evidence on its own (an expired session, a
proxy, a missing route or a transient access recompute can answer it): Django's
`documents/{id}/` is asked once (`djangoConfirmsRefusal`) and only its own JSON 403 or 404
confirms it; a 200, 401, 5xx, transport failure or any 403/404 that is not
`application/json` (a proxy, WAF or SSO gateway page, a router's plain-text 404 during a
deploy, an empty body) leaves the retryable "Couldn't open" (or the replica on screen). On
these refusal reads only an `application/json` 403/404 is a refusal at all
(`DocsAPIClient.refusalRead`, `requiresJSONRefusal`); any other is no answer (`.server`, an HTML
404 still `.routeNotFound`), and everywhere else the mapping is unchanged. Every refusing read and the Django check are bound to the sign-in they
were sent under (`signInIsCurrent`, as saves are), so a 403 answered during a cookie handover
changes nothing. The same holds for "Keep the server version": its `formatted-content` and
collaboration reads are refusal reads, and a 404/403 Django does not confirm leaves the conflict,
the local text and the caches in place with the retryable refresh error; only a confirmed one
becomes unavailable. The open's fetch only reports the refusal; the purge and close happen after the
open's currency, availability (Work Offline or a lost path) and cancellation checks, and with a
page on screen availability and unsent work are looked at before Django is asked, after it
answers, and again once the session has closed (a change then reopens the page as it was). An
HTML 404 (`.routeNotFound`), a config failure, a 5xx, a transport error or a superseded open
changes nothing, and neither does a refusal while unsent work names the page or a store of it
cannot be read (`mayForgetPageAfterRefusal`, `canSafelyRemoveCleanReplicas`): any account's draft on
this server or waiting for one, a queued or in-flight save, a pending create or deletion, a
queued photo, an unsent native journal, provisional text (unreadable included), typing not
yet journaled in the page or a table/column surface it opened (a held key, marked text, a
composition to recover), a pending title edit, media being prepared, or a replica another
surface holds. The input settles and is looked at again before the close; a replica that
still cannot be removed once closed opens again as it was. The replica stays on screen and
on disk, and its save still reads the cached title and baseline.

#### Conflict hold

**A native draft's text is merged, not asked about.** Its save sends Yjs updates the server
combines with whatever is there, so when the server's text moved on `draftSyncDecision`
(`mergesBody`) answers `.push` with `.mergesWithServer`. Once that text has landed,
`hasMergedNotice` turns true and an open page shows the toast "Changes made elsewhere were
added" once and fetches the server state, so both edits are on screen; a closed page shows
it when next opened. The mark is in memory only. A conflict is still recorded when both
sides renamed the page, when the titles differ and no baseline says who renamed, and by the
create migration. A conflict recorded earlier keeps waiting for the user's choice.

A **classic** draft would overwrite the server's text, so its conflict is asked about, never
merged. `draftSyncDecision` returns
`.conflict` when the server body moved past the draft's `DraftBaseline`; the coordinator
records a `SyncConflict` (the server's `updated_at` only, so "keep the server" must
re-fetch) and `enqueue` **holds** the push: it writes the draft and the queued slot but
starts no save, so nothing can overwrite the conflicting server copy unasked.
`syncPendingDrafts` skips a conflicted draft. Detection runs in the replay, in
`enqueue`'s own decision when the native route opens a stored draft (including its
`.pendingSync`/`.failed` early return), and in the create migration's resume path.
`resolveConflictKeepingLocal` releases the held push and advances the baseline to the
server state the user chose to overwrite; `resolveConflictKeepingServer` fetches before
it discards. The record is persisted on the draft and rehydrated at launch. Every purge
path clears it, or the hold wedges the document's saves permanently. The full rules,
including the invariant that a conflict is only recorded with no save in flight, live in
[`standards/editor-save.md`](standards/editor-save.md).

#### Draft replay

`syncPendingDrafts()` is the repeatable funnel for the reconnect, foreground and launch
triggers (`recoverDrafts()` is the once-per-process launch wrapper). An overlapping
trigger is coalesced, not dropped. It skips a `.failed` draft (the user's retry owns it),
records a conflict for a diverged `.pendingSync` draft (a classic one, or one renamed on both
sides) and for a legacy baseline-less `.discardServerWins`, and marks a 404/403 classic draft `.failed` rather
than deleting it. A baseline-carrying draft is never silently discarded.

#### Subpages

`loadChildren()` runs concurrently with the open (`async let`), so opening costs the
slower read rather than the sum. It keeps its own latest-wins `childrenGeneration`, which
every purge bumps. `subpages` is optional (`[Document]?`, nil = not fetched this
session), so the empty-state copy is suppressed until a fetch has succeeded; a document
created on this device reports its level as known-empty. `mergedSubpages` folds the
session-scoped local creates in at read time. "Add a subpage" is gated only on the page
being available: it is hidden, and `addSubpage` refuses, while the page is unavailable or
no longer available (a conflict 404 or a landed deletion keeps the `.native` route, so the
route alone is not enough). Otherwise it mints locally when the POST cannot be taken, and
shows `create.needs_online` when there is no saved server setup to mint against. The
drawer's footer, which says the same, follows the same gate.

### 3. Cache stays consistent on save

On a **successful** save, `DocumentSaveCoordinator` writes the just-saved
markdown and title into the content cache with `syncedAt = now`. Both save
requests (`setContent`, `updateTitle`) are void PATCHes with no response body, so
**no server timestamp is available at save success** — so the entry records
`serverUpdatedAt: nil` (truthfully "unknown after a void save"; §1), i.e.
`(documentID, title, markdown, syncedAt: Date(), serverUpdatedAt: nil)`, written
whether or not a prior entry existed (a save after eviction recreates the entry).
Fetch-sourced writes (`cacheServerCopy`, `applyResolvedServerMetadataForNative`) do
record the fetched `updated_at`, so a later open can build a draft baseline from
the cache. The coordinator owns
the reliable save-success point (saves can complete after the editor is
dismissed), so the write lives there, not in the view. The coordinator gains a
`DocumentContentCacheStore` dependency (injected, with a production default),
used only on save success. Draft/`PendingDraftStore` lifecycle is otherwise
unchanged.

### 4. UI: the sync caption, the conflict pill and the offline banner

- **Header subtitle → real sync status** (`syncCaption`, `EditorView.swift`), in
  precedence order:
  0. a **recorded sync conflict** (`hasConflict`) outranks everything, including
     "Synced X ago": a passive "Saved on this device" with no affordance, because
     the push is held and nothing here can send it (see the conflict-pill bullet
     below).
  1. **unsaved local content** — a stored draft, a parked save, or journaled native
     edits the debounce has not handed over yet → the save-oriented wording wins
     **regardless of `lastSyncedAt`**. Within this tier, in order:
     - `.failed` → "Couldn't save · tap to retry", **offline included** — the
       only affordance that unpins a document whose save failed;
     - `.pendingSync` → "Saved on this device · syncs when online", doubling as a
       manual retry only when the device is actually online (where the
       reconnect/foreground triggers can't fire);
     - `.dirty` → "Edited just now", above the offline wording: dirty means the
       content is not on disk until the flush writes the draft, while "Saved on
       this device" asserts durability;
     - then, and only then, offline → "Saved on this device";
     - otherwise the coordinator's state as the VM maps it (`saveState`):
       "Saving…" / "Saved" / "Edited just now" for `.idle`.

     After eviction, "no cache entry" does not imply "never synced" — a
     previously-synced doc with a stranded draft must not read "Not synced yet".
  2. clean with `lastSyncedAt` → **"Synced X ago"**.
  3. brand-new document with neither cache entry nor draft → "Not synced yet"
     (or empty).

  The precedence selection lives in the view (driven by VM state), per the
  navigation-in-view convention; the pure formatter produces only the rule-2 copy.

  Mechanism for "live": wrap the caption in
  `TimelineView(.periodic(from: .now, by: 60))` and pass the timeline's
  `context.date` into a **pure** formatter
  `syncStatusCaption(lastSyncedAt:now:locale:)` (note `documentRowDate` is *not*
  pure — it reads `Date()` internally; the new formatter takes `now` as a
  parameter, which is what makes it unit-testable). "Live" covers both: the
  immediate jump to "Synced just now" when a sync completes (state-driven via
  `@Observable`), and the minute-by-minute tick-over while the screen stays open
  (TimelineView).
- **Sync-conflict pill & sheet.** Render a `danger`-tinted "Sync conflict · tap
  to review" pill whenever `viewModel.syncConflict != nil` — **including while
  editing**: the enqueue-hold parks the save, so a typist would otherwise have no
  signal *and* no way out. For the same reason `syncCaption` takes `hasConflict`
  and degrades to a passive "Saved on this device": while the push is held,
  `.pendingSync`'s "syncs when online · tap to retry" would promise a sync that
  cannot happen and offer a retry that re-enqueues straight back into the hold.
  **The editing surface applies the identical precedence** — `saveStatusDisplay`
  (`SaveStatusIndicator.swift`), the pure resolver behind its save-status row: it
  is the surface the user is actually looking at while typing, and a save can be
  held *mid-session*, where the raw state would render as "Saving…"/"Saved" (a
  sync that is not happening) or offer a `.failed` "tap to retry" that only
  re-parks. Under a held conflict it shows a passive "Saved on this device"
  (`cloud_off`) and offers nothing, leaving the pill as the sole affordance.
  `.dirty` keeps its **Save** funnel: the newest keystrokes are not on disk until
  the flush writes the draft, so "Saved on this device" would be a lie there — and
  the tap still persists them (held, but safe). Tapping the pill presents
  `ConflictSheetView` — a flat `SheetHeader` list (per the design system) offering
  **Keep my version** (`resolveConflictKeepingMine()`; the line under it says the title is
  kept and the text added for a native draft, and that the server copy is overwritten for a
  classic one) and a destructive,
  confirmation-gated **Keep the server version** (`resolveConflictKeepingServer()`),
  plus a footnote that overwritten versions are restorable from the web's version
  history. See *Conflict hold* above.
- **`OfflineBanner` gated on a real copy.** Show **"Working on the copy saved on
  this device"** only when `isOffline && viewModel.hasLocalCopy`. Offline with
  nothing cached falls through to the normal error/empty state. The wording is
  mode-neutral deliberately: the banner sits above both the read-only cached page
  and the native editor.

### 5. Navigation / wiring

`EditorScreen` and `EditorViewModel` gain a
`contentCache: DocumentContentCacheStore? = nil` parameter (seam whose production default
is a store bound to `client.serverOrigin`), as do `DocumentSaveCoordinator` and Search;
Attachments binds its default from its own `serverOrigin` parameter. This is
deliberately **not** the `saveCoordinator` pattern (a single app-scoped instance
threaded everywhere as a required parameter): the content store is **stateless**
(§1), so independently-constructed instances over the same directory are
consistent, and per-site production defaults keep initializers small. No change
to what the Home list passes (still a `Document` / id).

#### Drafts belong to an account and a server

Every `PendingDraft` carries `ownerUserID` and `serverOrigin` (Optional on decode, like every
field added to it). A `PendingDraftStore` is bound to one server (the coordinator's is
`client.serverOrigin`); `save` stamps the signed-in account and the store's server (a native
draft keeps its replica's `scope.ownerUserID` and `scope.serverOrigin`, whatever its stamps say;
a draft already stamped keeps its stamp),
and stores it under `<owner>|<document>|<server>`, so two accounts' drafts of one shared
document, or one account's drafts of the same page id on two servers, never replace each
other. `draft(for:)`, `allDrafts()` and `remove(documentID:)` see only the signed-in
account's drafts on the store's server, and nothing while `SignedInUserStore` answers nil — so
the editor restore, the local-document titles and every replay in `DocumentSaveCoordinator`
fail closed exactly as the owner-scoped create and delete stores do. Nothing ever deletes
another account's or another server's draft; it stays on disk, hidden, until that account
signs in to that server again. Because a hidden draft is still someone's body, the create
replay skips — and Discard refuses to drop — a record with a draft this store cannot read for
its owner under its local id (any account's) or its posted id (one set aside for nobody, or the
owner's still waiting for a server — not the owner's filed on another server); the record stays. An uploaded photo's record and bytes are collected only once no draft on any
server still names it, and while one kept that way has nothing of this account's to rewrite,
its commit leaves this account's draft to the sync pass rather than pushing it unfetched.

Protections that must hold whoever is signed in read `allDraftsOfEveryAccount()` (every
server's too) instead: backup protection, the replica purge/eviction keep-set, ownership
repair and `clearNativeOwnership`, native ownership derived from a draft
(`anyAccountReplicaScope`: this server's replica first, another server's only when this one has
none), the "belongs to another account" refusals and whether a queued photo is still
referenced. The conflict holds and whether any account has classic edits waiting read
`allDraftsOnThisServerOrWaiting()`: this server's drafts plus every owned draft still waiting
for a server, which its account's next sign-in may file here (so its hold is in force before,
and nobody types over it meanwhile). Another server's draft neither shows a conflict here nor
opens the page as waiting to sync. Native mode does not seed a replica (and so an ownership
marker) over those classic edits; it opens the document read-only. `enqueue` keeps a stored
conflict stamp the in-memory holds lack rather than erase it.

**Work carries the sign-in it started in** (`SignedInSession`: the account id, or nil, and
`SignedInUserStore.epoch`). An editor captures it when it loads and passes it to `enqueue`:
the draft is filed under that account, and sent only while that account is the one signed in.
A save captures it at
`start`, so `finish` stamps and removes *that* account's draft and writes the content cache
only while the same sign-in is in front of it (`DocumentContentCacheStore.save(_:during:)`);
the editor's fetches write the cache under the same rule. While its session is not the one in
front of it (`EditorViewModel.loadedSessionIsCurrent`) an editor reconciles, retries, resolves
and purges nothing — its reads go through the live session, so it would otherwise take another
account's draft for its own or delete that account's cached body. `EditorScreen` replaces its
view model when a known account other than its own is signed in under it — including any, for
one loaded while the account was unconfirmed (`SignedInSession.isAnotherAccount`, checked again
when an off-screen editor comes back): the old one disappears, flushing its pending native
save under the account it loaded for rather than sending it as this one, and a document only
this device holds closes instead, having nothing to reload as.

**Read-only while the account is unconfirmed, or another account has unsent edits here.** While
the session has no known account (a re-login's cookies are handed over and `/users/me/` has not
named them yet) every open page is read-only with the note "Checking your account…"
(`NativeEditUnavailableReason.accountUnconfirmed`).
An edit open at that moment ends, kept for the account it belongs to. Editing comes back by itself
once the account is named — in place for the same account; a page loaded while unconfirmed is
reloaded as the named account. Pull to refresh, reconnect, foreground and a relaunch retry the
check (`HomeViewModel.refreshSignedInUserIfUnknown`, `ProfileViewModel`). A relaunch after a
re-login that was never confirmed forgets any account learned meanwhile before the previous
cookies are restored (`SessionStore.forgetAccountAfterUnconfirmedHandover`), so the restored
session is checked again rather than paired with the new account's id. The forget is one-shot:
its own persisted flag is raised when a handover starts and consumed only once the restored
snapshot is back — by the launch store after a successful restore, by a sign-in or background
refresh that saved the cookies — and removed by a sign-out, so a transient Keychain read failure
keeps it pending and a later launch keeps the account it re-learned from the restored cookies
instead of staying read-only until the next sign-in. A build that predates the flag recorded the
handover only in the web-login counter, so an absent flag with a non-zero counter is pending too.
Nothing is written or
sent for an unknown account. On a shared page where another account on this device has unsent
classic edits, the page is read-only for this one with a note saying so
(`hasClassicDraftOfAnotherAccount`, `.anotherAccountsEdits`); those edits stay safe until their
account signs back in and syncs. The notes offer no action. A draft set aside for nobody locks
nobody out.

**In-memory per-document state is per account too.** The parked saves (`queued`), the
content on the wire, the last confirmed push, the conflict holds, the save states, failure
reports and known server titles live in `AccountScoped` maps read and written for the account
drafts are scoped to: after an in-place re-login as someone else, the previous account's parked
saves, holds and failures are neither shown, released nor sent, and they are there again when
that account returns. A save settling after a switch drains its own account's parked follow-up
(that account's write-ahead draft is on disk for its replay) and lets the current account's
follow its own session; an edit filed under another session drops what that session had parked,
so the newer draft wins. The live-collaboration replicas and sockets remember the account they
were opened for: once another account is known to be signed in (a re-login, or a `/users/me/`
retried after a failed confirmation) theirs are closed; the same account confirming a
silent re-login keeps its sessions. A reconnect or foreground resume rebuilds a
session only for the known account it was opened for; with another account or no account known it
closes the socket and its replica, and the screen asks again with a fresh replica from the server.
Sign-out closes them all. The holds are
rehydrated at start from every account's drafts, each under its owner, because a fresh sign-in
builds the coordinator before `/users/me/` answers.

**The replay passes change nothing while the identities disagree.** The create, attachment and
delete passes authorise on a live `/users/me/` but read drafts through `SignedInUserStore`;
each requires the two to name the same account before it starts and again after every await
(a switch can land mid-pass) — otherwise it would read the owner's body as absent and POST an
empty document, drop a photo record whose placeholder is still in the hidden draft, or
complete a deletion against another account's draft. Every request of a pass is bound to the
sign-in generation it started in, and the check reads the same clock, so nothing is sent or
judged in the window between a login writing its cookies and the identity store hearing of it
(a 403 there must not drop a tombstone or re-parent a sub-page). `HomeViewModel.syncPendingDrafts`
refreshes an unknown identity before the replay. A deletion completed for one account
(`discardPendingWork`) never takes another account's create record or sub-pages with it.

**A draft without an account** (a bare `<document>` key or an `unknown-<epoch>|<document>` slot,
both from an earlier build) is only ever read now: the coordinator writes nothing while no account
is known, and `PendingDraftStore.save` never replaces an occupied bare key. It is set aside like
any other: shown to nobody, replayed by nobody, never deleted.

Drafts from before account scoping carry no owner. `SchriftApp.init` calls
`assignOwnersToEarlierDrafts()` once (a persisted flag) before any sign-in can name an
account, so a sign-in that follows a sign-out cannot claim the previous account's work:
they go to the account signed in at that launch, or — with none known, including a
login handover not yet confirmed, which may be another account's — they keep their bare
`<document>` key and are set aside. Blobs that do not decode yet are recorded with that same
account (or none), and `recoverQuarantinedDrafts` gives their ownerless drafts to exactly it,
never to whoever is signed in at the repair, keeping one draft per account and document.
Drafts an older build writes after the migration also land on a bare key and stay set aside.
Drafts from before servers were recorded are placed by `assignServersToEarlierDrafts()`, run
right after (its own flag) on a store bound to the stored server — the last one a sign-in was
confirmed for, read before `SessionStore` is built (signed out, it forgets an address carrying
credentials), so signed out or after a forgotten handover too. A draft's own evidence wins, in
order: a native draft's replica server, the server a pending create under its local or posted id
was minted against, the server a queued photo its body names (`schrift-attachment://<localID>`)
was queued against. Otherwise it goes to the stored server only when it has no owner or its
owner is the account signed in now. Any other owned draft — even while a session of a not yet
known account exists — may have been written on another server, so it keeps no server,
shown nowhere, until its server next names that account and `assignServerToDraftsOf` files it on that
server (its own evidence still first): a confirmed sign-in (`SessionStore.signIn`), a `/users/me/`
that learns the account outside one (`HomeViewModel.refreshSignedInUser`, Profile's fetch through
`DocumentSaveCoordinator.fileWaitingDrafts(of:)`), or a `recoverQuarantinedDrafts` while it is
signed in. No other account's drafts move then. Only an ownerless draft left with no server (none was ever
stored) stays set aside for good. Two drafts placed in one slot keep the newer. Unreadable blobs
are recorded with the stored server and the account signed in then, and
`recoverQuarantinedDrafts` places their drafts by the same rule. An older build re-encodes drafts without `ownerUserID` or
`serverOrigin`, so the store reads them back from the key.

### 6. Delete & sign-out keep local state consistent

- **Local delete** (options sheet): `EditorViewModel` gains
  `handleDidDelete()`, invoked in the options sheet's onDeleted path before the
  existing `onDeleted` closure is forwarded. It calls
  `contentCache.remove(documentID:)` and asks the coordinator to drop the
  document's queued/pending work (cancel any coalesced save,
  `PendingDraftStore.remove(documentID:)`). Without this, a deleted document
  remains reachable from retained Search/Shared results (and, historically, the
  since-removed `DocTreePanel`), renders its full cached content instantly, and —
  because a transient fetch failure leaves the cached body readable — reads as
  alive indefinitely. The 404/403 purge (§2) is defense-in-depth for deletes
  performed on other devices.
- **Sign-out**: the sign-out flow calls `contentCache.removeAll()`, which removes
  every account's folder (threaded through the existing sign-out path — e.g. alongside where `SessionStore.signOut`
  is invoked in the root flow). Full document bodies must not survive sign-out on
  disk. Covered by a test (sign out → `content(for:)` returns nil).
  `AttachmentCacheStore().removeAll()` sits on the same line for the same reason
  (see below). The content cache is cleared from `RootView`'s `onSignOut` closure,
  **not** from `SessionStore.signOut()` — a new sign-out path must call it
  explicitly; the attachment cache is cleared there and also by `SessionStore`
  itself (`clearAttachmentCache`, on sign-in, cookie handover and sign-out).

### 7. Attachment bytes: `AttachmentCacheStore` (2026-08-07)

Downloaded file attachments (PDF, docx, …) are cached on disk so a document read
online stays fully readable offline, previews included. It follows
`DocumentContentCacheStore`'s pattern — one file per entry under
`Application Support/dev.llun.Schrift/AttachmentCache/`, `isExcludedFromBackup`
(the bytes are re-downloadable from the user's own server), stateless over its
directory, never throwing to callers, cleared on sign-out — with three
deliberate differences, and one guard: a write that started before a clear (a
download still on the wire at sign-out or an account switch) is refused, because
the file name carries no account and a late write would hand the next account
this one's bytes. `removeAll` bumps a per-folder generation shared by every
instance (keyed by the symlink-resolved path); every writer (`AttachmentLoader`,
`VideoPosterLoader`'s copy, the upload seed) reads it before its first await and
passes it as the required `ifGeneration`, which the store compares under the same
lock right before writing. Only account changes clear it (`SessionStore`,
`RootView`), never a lazy observer, or downloads started since would be refused.

- **Recency is last *use*, not last write.** `cachedFileURL(for:)` bumps the
  file's mtime on a hit. Attachments are read-hot: a write-recency cache would
  evict the one the user keeps reopening. This is the one accessor in the app
  with a deliberate side effect, and it is documented at the call site.
- **Two caps, not one** (`attachmentCacheEvictions`, the pure selection function,
  by analogy with `contentCacheEvictions`): 100 entries **and** 200 MB. Sizes here
  span orders of magnitude, so a count alone would let a handful of videos fill
  the disk and a byte cap alone would let thousands of tiny files accumulate. Two
  properties are load-bearing: the **most-recently-used entry is never evicted**
  (the store evicts immediately after writing, and evicting the file just written
  would make the loader re-download it forever), and the walk is **greedy** — an
  oversized entry is skipped without taking older, smaller ones with it, trading
  strict LRU order for cache utility.
- **File names carry both server ids** (`{document-uuid}_{file-uuid}[-unsafe].{ext}`),
  built from the classifier's validated parts. The author-controlled display
  label never reaches the filesystem, and the store re-checks for a separator or
  `..` anyway, because `AttachmentDisplay` is a freely constructible value type.
  The **document** id is in the name because the server's identity for an
  attachment includes it and its access check is per document: keying on the file
  id alone let a co-author of document B name a file id the reader had cached
  from document C and be served C's bytes with no request at all, so the server
  never got to say whether B has that attachment.

What this buys offline: an attachment downloaded while online previews in
airplane mode, and one that was never downloaded says so ("Available when
online") without issuing a doomed request. `isOffline` is chrome only — it never
decides whether a *cached* attachment opens — but that is a property of one
specific choice, not something that falls out for free. The card passes
`allowsNetwork: !isOffline` into `AttachmentLoader.loadIfNeeded`, so **offline
withholds the network and not the disk**. Skipping the call outright while
offline, which is the obvious reading, also skips the disk read; since the
session-scoped loader starts empty, a cold launch in airplane mode then rendered
"Available when online" over bytes that were sitting in the cache — the exact
scenario the cache exists for. A disk read costs no request, which is the only
thing offline is meant to suppress.

**Inserting** an attachment (2026-08-07) is withheld offline and on a document
with no server id yet, for the reason photo insertion always was: it POSTs a
multipart attachment and there is no queue for one, so offered offline it would
open the picker, read the file, and only then fail. Everything *after* the upload
is ordinary editing — the `.attachment` block dirties the document and the
write-ahead draft pipeline carries it like any other edit, including offline.

Nothing else about attachments touches drafts, saves or the replay: the byte
cache is read-side only, and the block's own persistence is the existing save
path. One consequence worth knowing: a queued draft holding an attachment line
replays through the unchanged coordinator, and classification happens at PATCH
time on the client (the encoder reads the origin off its own `baseURL`), so a
draft written before this feature existed still encodes as a `file` node when it
finally syncs.

### 8. Displayed image bytes: `ImageCacheStore`

Images successfully viewed online remain available in reading and editing,
on document reopen, and after offline relaunch, while retained by the bounded
cache. `ImageCacheStore` stores bytes under
`Application Support/dev.llun.Schrift/ImageCache/`, excludes the directory from
backups, writes atomically with file protection, and caps it globally at **100
entries and 64 MiB**. Individual images above 12 MiB, invalid image bytes and source images above
48 megapixels are refused before bitmap decoding rather than exempted from the
cap. Reads touch modification dates; least-recently-used eviction protects the
just-written entry while enforcing both caps. As with other bounded caches, eviction means an
older image may need another online load.

Filenames hash a length-delimited tuple of server origin, opaque session
namespace, and the **entire URL**, including its query. Neither author paths nor
signed URLs become filenames. Changed URLs and different accounts/servers never
share bytes. The namespace persists across relaunch, rotates synchronously when
login cookies change hands (even if confirmation fails), and is removed at
sign-out; late requests cannot refill the previous namespace. Cookie handover
removes the persistent namespace immediately and creates a temporary in-memory
one. Only signIn saving the matching Keychain cookie snapshot makes its namespace
reusable on relaunch; a failed confirmation or cookie write cannot restore old
credentials together with the new account's images. SessionStore clears downloaded
bytes at every handover/sign-in/sign-out through its existing injected callback. RootView clears
all downloaded image bytes on sign-out. This store is independent of
`PendingAttachmentStore`, whose unsent photos must survive sign-out.

`ImageLoader.loadIfNeeded(_:allowsNetwork:)` always consults disk, even when
network is withheld. A cold offline hit displays the image; a miss keeps an image
card with “Image available when online” and its original URL. Requests are joined
and owned by the loader across mode changes. Failed loads remain image cards
with an explicit Retry and secondary URL action; an image transport failure is retried once
automatically when loading resumes with the network allowed. External images fetch only
after exact-URL consent; cached external bytes render without networking, but a
cold evicted external image requires consent again. Consent is never stored on
disk. Redirects cannot leave the initial origin, and external requests carry no
server cookies. See [displayed image loading](architecture.md#displayed-document-images).

### 9. The account's profile: `CurrentUserCacheStore` (2026-08-15)

The Profile screen showed **"—"** where the account's email belongs whenever the
device was offline, and its account detail was unreachable behind a disabled row —
on a screen whose every other row (appearance, language, server host, app version)
renders fine with no network. The cause was that `/users/me/` is the only source of
those fields and `ProfileViewModel` held the response in memory only: `load()`
assigned `user = await fetchedUser` from a `try?`, so a failed fetch actively
replaced whatever was there with `nil`.

`CurrentUserCacheStore` (`dev.llun.Schrift.currentUser`, a JSON `CurrentUser` in
UserDefaults, read-through like `SignedInUserStore`) gives that row the same
treatment the document lists already get from `DocumentCacheStore`:

- **Seeded synchronously in `ProfileViewModel.init`.** The screen renders `user` in
  its `body` and only then runs `.task`, so anything awaited is a frame too late to
  be the sole source — offline, that frame's placeholder was the permanent state.
- **`load()` takes its user from a successful fetch, and otherwise re-reads the
  store** — it never keeps what is already on screen. The entry on disk survives a
  failed fetch, so offline the row is unchanged; but the in-memory copy is not the
  session-scoped one and the store is, which matters twice. `ProfileViewModel` is
  `@State` in `MainTabView`, and `MainTabView` is **not** rebuilt across a re-login
  (the sheet is presented over it while `isAuthenticated` stays true), so a retained
  `user` can belong to the account that just went away — after re-authenticating as
  somebody else, keeping it would display the previous account's email until a fetch
  succeeded. And at launch `MainTabView.init` runs *before* `RootView`'s task fills
  the cache, so a one-shot seed would leave Profile empty for the rest of the session
  if the network died in between. The server-version row, which hides itself when
  nil, is deliberately *not* preserved — it describes the server, which may have been
  upgraded since.
- **A response carrying no account detail counts as no answer.** Every field is
  `decodeIfPresent`, so a `200` answering `{}` is a valid all-nil `CurrentUser` that
  would pass a bare `if let` and destroy a good profile; `carriesAccountDetail` gates
  both the display and the write-through (`CurrentUserCacheStore.remember` applies it
  too, so the `HomeViewModel` caller is covered). An id with no name or email *is* an
  answer — that is this account, and a row falling back to "—" is honest where
  forgetting the account is not. `language` is deliberately excluded from the test:
  it is a preference, not identity, so a payload carrying only that would be one
  junk field short of `{}` and would destroy a good profile through the very guard
  written to stop it.
- **Two callers write through**: `ProfileViewModel.load` and
  `HomeViewModel.refreshSignedInUser` (launch and post-re-auth). Without the
  second, a user who signs in and never opens Profile while online would still
  find nothing cached on their first offline visit — the bug moved, not fixed.
  The app's other `/users/me/` calls deliberately stay out of it: the save
  coordinator's three replay gates and RootView's awareness provider take only the
  id or the display name from the response, and none of them is a Profile refresh.
- **The re-seed happens *before* the fetch, and nothing learned under a replaced
  session may be written after it.** `load()`'s first line that touches `user` re-reads the store, so a
  session change blanks the row at once rather than after a round trip — or after a
  ~60s timeout, if connectivity died right after the re-login, all of it spent
  displaying an account that is gone with its detail screen one tap away. On an
  ordinary visit the store holds what is already on screen, so that line is a no-op.
  And because keying the task on the session makes `load()` restartable, the restart
  *cancels* the load in flight: cancellation is cooperative, so both awaits are
  followed by a `Task.isCancelled` guard, or a load whose `/users/me/` had already
  resolved would resume and write the previous account back into both stores —
  re-arming `SignedInUserStore`, which gates whose unsynced documents may be listed
  and replayed. `signedInUser.remember` sits beside the user write, before the second
  await, so there is one such window rather than two.
- **The row reloads on a *session* change, not only on appearing.** Clearing the
  store is half of scoping the row to the session; the other half is that
  `ProfileViewModel` is `@State` in `MainTabView`, which the re-login sheet is
  presented *over*, so a plain `.task` never re-runs after the sheet is answered.
  `SessionStore.signInGeneration` — bumped by `signIn`, never by an expiry or a
  cancel, since a dismissed sheet must keep showing what it showed — keys
  `ProfileScreen`'s `.task`. Without it the round-1 re-read fixes the *value* while
  nothing asks for it, and the previous account's row survives until the user
  happens to switch tabs.
- **One predicate decides whether the row is tappable**: `accountDisplayName`, the
  same one `AccountScreen` branches on. `user != nil` is not the same question — an
  id-only response satisfies it and pushes straight into the unavailable state, and
  now that such a response is *cached* it would do so on every launch.
- **Cleared at sign-in *and* sign-out**, in `SessionStore` beside
  `SignedInUserStore.clear()` (plus RootView's belt-and-braces call — deliberately
  unlike §6's "called from RootView's `onSignOut`, **not** from
  `SessionStore.signOut()`" rule, which is about the *content* caches: this one has
  to go on sign-*in* as well, which only `SessionStore` sees). Unlike the
  drafts, create records, tombstones and queued photos — which survive a sign-out
  because they may be a document's only copy — this is re-fetchable server data
  whose only use is naming the current account, and it is *displayed before any
  fetch*, so a kept entry would put the previous user's name and email on the new
  user's screen, indefinitely if they are offline.
- **Cleartext PII at rest, accepted deliberately.** The entry holds an email and a
  full name in a UserDefaults plist, which — unlike `DocumentContentCacheStore` — is
  backup-included. Keychain is the wrong home (not a credential; the
  background-launch readability argument applies as it does to `SignedInUserStore`),
  and the exposure is comparable to the document *titles* `DocumentCacheStore`
  already keeps beside it. It is never logged or transmitted, and it goes at
  sign-in and sign-out.
- **Kept separate from `SignedInUserStore`, deliberately.** That store answers
  *whose session is this*, which gates what may be listed and sent for offline
  documents — a wrong answer sends one user's work into another's account — so it
  stays written only from a live fetch and fails closed. This one answers *what do
  we show*, where staleness costs a name one rename out of date. Hence
  `ProfileViewModel` seeds its display from the cache but passes only the
  **fetched** id to `signedInUser.remember`.

An undecodable blob (a later schema) reads as no user, which degrades to exactly the
pre-cache behavior: both readers already render "we have nothing" for nil.

**Two accepted residuals, both strictly narrower than what this closes.** A re-login
that completes while the *Account detail* is pushed leaves that screen naming the
previous account until the user pops back — `ProfileScreen`'s `.task` is not running
while the detail covers it, and the detail is handed `profileViewModel.user`. And the
cancellation guard is a *check*, not a barrier: if the old load's continuation is
scheduled ahead of the cancel on the main actor, it still writes. Closing that one
properly means comparing a captured `signInGeneration`, which would mean handing the
view model the session identity — not worth it for a window this narrow, which the
restarted load then corrects anyway.

**The gap this store used to inherit, and how it was closed (2026-08-15).** The
clearing guarantee above was not absolute, because it hung off `signIn`.
`WebLoginView`'s coordinator syncs the web view's cookies for the server (`serverCookies`;
see [networking](standards/networking.md)) into `HTTPCookieStorage.shared` *before* the confirming `GET users/me/` runs, and both
`ReauthenticationViewModel.handleLoginComplete` and `ConnectViewModel
.handleLoginComplete` called `signIn` only if that request succeeded. A transport blip
or a 5xx on the confirm therefore left the new account's cookies live with nothing
cleared — and, crucially, *stably*: the new session no longer 401s, so dismissing the
sheet ended the flow for good and the app ran with B's cookies, A's cached profile and
A's `signedInUserID` until the next successful `/users/me/`.

The fix is `SessionStore.noteSessionCookiesReplaced()`, called by both view models
**before** the confirmation rather than after it — the cookie handover is what
invalidates the identity, and it is the half of the flow that always happens. It
clears both stores (through the private `forgetSignedInIdentity()` that `signIn` and
`signOut` also call, so a later piece of account-scoped state has one home) and bumps
`signInGeneration`, without which `ProfileViewModel`'s in-memory copy would keep the
previous account on screen behind a `MainTabView` the sheet never rebuilt. It is not
fired by opening or cancelling the sheet: no cookies changed hands there, so the
dismissed-sheet contract still holds, exactly as at `noteSessionExpired`.

What that window actually cost is worth recording, because the obvious reading of it is
wrong in one direction and an over-correction is wrong in the other. A's unsynced
documents were listed to B — the disclosure `belongsToSession` exists to prevent, and
the worse half of it, since B could open and type into them. Anything B created or
deleted was stamped `ownerUserID = A`, and that did **not** replay into *B's* account:
`runCreatePass`, `runDeletePass` and `runAttachmentPass` each gate on a live
`client.currentUser()` rather than on `SignedInUserStore`, so while B held the session
the record was inert. But inert is not defused. The record matches `belongsToSession`
again the moment **A** signs in on this device, and is then sent under A — B's document
POSTed into A's account, B's queued deletion of A's document actually made. That is
exactly what `belongsToSession`'s own comment already warns about ("the edit lands in
*their* document when they sign back in"); the misattribution was deferred, not
avoided. The display half was the mildest of the three.

The new failure mode is fail-closed. When the *same* account re-authenticates and the
confirm blips, their local-only documents drop out of the lists and all three create
affordances refuse to mint another — Home's `+`, `EditorViewModel.addSubpage` and
`PagesTreeViewModel.addPage` — because every one of them keys off an owner nothing can
name; create records themselves stay protected unconditionally by `isPendingCreate`, so no
*document* is lost.

**That last guarantee is about creates, and it does not generalise** — worth saying, because
two neighbouring subsystems key off the same owner and neither is covered by it. A **queued
photo** was the one that could genuinely lose data: `pendingAttachmentDisplay` collapsed
"unknown session" into "another account's", so during the window the card declared the photo
gone — over bytes sitting on disk, of which `PendingAttachmentStore` holds the only copy —
and offered a Remove that really does delete them. That contradicted the rule
`isAttachmentReplayable` states for the identical condition ("kept, silent, and untouched …
no requests *and* no deletion"), and it is fixed here by giving the unknown-session case its
own non-destructive state, `PendingAttachmentDisplay.unattributable`: no claim about the
photo, and no actions. It may not simply render the photo either — an unknown session is not
*proof* of the same account. **Queueing a new photo** refuses as well, with the generic "Couldn't add the photo" —
fail-closed, nothing written and nothing lost, so it costs the attempt rather than any
content. A **queued deletion** shares the collapse in
`isListablePendingDelete` with a smaller consequence and is deliberately left: the row stops
drawing struck through and its tap opens the document rather than offering the undo.
Meanwhile `isPendingDelete` fails closed on the current server while identity is unknown
(blocking saves, moves, pins and subpages) and is the editor's gate
(`EditorViewModel.isDocumentPendingDelete`): the pending-delete banner shows whenever it holds,
and its Undo only where `canUndoPendingDeleteForThisDocument` — the scoped predicate
`cancelPendingDelete` acts on — says it can. `hasPendingDeleteOnAnyServer` holds device-wide protections (replica keep-sets, open-editor
sync kicks, refusal cache guards) until identity heals. A **new** deletion started during the
window is a third case rather than part of that one: `DocumentActions` requires a known owner
to queue a tombstone, so a retryable failure surfaces the caller's error instead of queueing —
fail-closed, nothing written, nothing lost. **Fail-closed
is only half of it, though — staying closed would be its own bug.** The other writers of
`SignedInUserStore` run at launch, after a *successful* re-auth, and on a Profile visit —
none of which a user sitting on Home will hit — so nothing would re-ask until the app was
relaunched or Profile happened to be visited, and the sheet
often completes unattended (`WKWebsiteDataStore` still holds the IdP's cookies), which
makes a plain transient blip enough to reach that state with the same account signed in.
`HomeViewModel.refreshSignedInUserIfUnknown` closes it: `refresh()` and
`syncPendingDrafts()` — pull-to-refresh, reconnect, foreground — re-ask `/users/me/` while
and only while the answer is missing. Those three already mean "catch up", and the guard
means a session that knows who it is pays nothing.

It carries a **second** guard on `schrift.workOffline`. That one is not redundant with
`load()`'s: this runs *ahead* of `load()`, so the early return cannot cover it, and
`HomeViewModel` is one of the three view models [`standards/persistence.md`](standards/persistence.md) names as honouring the
preference — the same reason `createDocument` withholds its POST. Unguarded, every
pull-to-refresh in the mode would park the spinner on a `/users/me/` carrying cookies the
user asked not to send.

**Two things that guard does not mean, both worth stating so the next reader does not
over-read it.** The preference is not app-wide and this does not make it so: `RootView`'s
launch task and `ProfileViewModel.load` both fetch `/users/me/` without reading it, so the
id is still learned on the next launch or Profile visit. That porousness is pre-existing,
unwidened here, and is exactly what keeps the withheld retry from stranding anyone. And the
guard has a real cost, recorded as an **accepted residual**: inside the mode a dropped
identity has no in-Home remedy any more — local rows stay hidden and `+` answers "Couldn't
create a document" every time, until a relaunch, a Profile visit, or turning the preference
off and pulling again, none of which the error message suggests. It is accepted rather than
fixed by asking anyway, because the mode's whole promise is that a read path does not reach
the network; but it lands in the mode where offline-created documents matter most.

**Re-learning the id is not enough on the passive path; it has to be followed by a load.**
`SignedInUserStore` is deliberately neither `@Observable` nor cached, so reading it
registers no SwiftUI dependency — learning the answer un-hides this device's local rows in
`recentDocuments` without invalidating anything that would draw them, and
`syncPendingDrafts` mutates no observable state of its own. This is the same trap that
function's own comment already records for a migrated row (the reconnect edge calls this and
not `load()`, and foreground's `loadIfStale()` can skip), and it takes the same answer. The load is gated on
having actually *learned* something rather than on having asked, so an ordinary reconnect
costs nothing. `refresh()` needs no such gate: it calls `load()` next anyway.

It is deliberately **not** hung off `load()`, and the reason is worth keeping. Passively,
a `/users/me/` on every Home appearance is more traffic than a rare recovery warrants. But
the decisive reason is mechanical: several `HomeViewModel*Tests` classes gate on *the first GET a
load makes* while holding `MockURLProtocol`'s single delivery thread on a semaphore, so a
request inserted ahead of the list fetches becomes that first GET, blocks the thread, and
cascades — 36 of 64 tests failing in 2833s, most of them tests that never call `load()`.
The same lesson as the `Thread.sleep`-in-a-stub rule: anything added to a request path
that tests gate on is not a local change.

## Documents created on this device (2026-08-01 storage/gates/replay; 2026-08-02 create UI)

Creation navigation carries the same one-time editing/title-focus intent online and offline.
The editor must restore the seed or edited draft before consuming it; it never opens an
uninitialized empty editor or sends a read/save to a client-minted UUID. The title is selected
for replacement without changing the draft. Subsequent title edits use the existing write-ahead
save coordinator and preserve the restored body. Reopening, including after local-to-server
migration, uses an ordinary reading route and cannot re-arm focus. This also applies to new
subpages, whether created below the document or from the Pages drawer.

Offline *creation* has landed — the non-goal above is withdrawn — and its **storage, its safety gates
and its replay have landed, and the create UI with them** — Home's `+`, the editor's
"Add a subpage" and the drawer's footer of the same name all mint records. They landed first and
separately because without them the existing pipeline does not merely fail to
create a local document, it **destroys** one.

**The shape of the problem.** The server assigns document ids, along with `path`
(a treebeard segment allocated from sibling ordering), `depth`, and the
timestamps; there is no client-supplied-id mechanism and no idempotency key. So a
document created offline necessarily exists under a **client-minted `localID`**
until a replay POSTs it and migrates everything keyed by that id.

**`PendingDocumentCreateStore`** holds one `PendingDocumentCreate` per such
document: `localID`, `title`, `parentID` (a *server* id, or nil for a root),
`createdAt` (replay order), `serverOrigin`, `ownerUserID`, `syncedServerID` (the two-phase
checkpoint the replay sets the instant its POST lands, so a relaunch resumes
instead of POSTing a duplicate), and `replayBlockedAt`/`replayBlockedBuild` (an
unreadable create response, scoped to the build that met it — see below). It follows the UserDefaults-store conventions and
is **backup-included**, like `PendingDraftStore`: for a document that exists
nowhere else, this record and the draft beside it are the only copies.

It is deliberately **not** a flag on `PendingDraft`. The draft already carries the
title and body, but it is removed by several legitimate paths, and a document
created but never typed into has no draft content at all — yet still has to be
POSTed. The record says *this exists*, separately from *this has unsaved text*.

**The invariant: no *save* may ever name a pending-create id.** Four gates in
the coordinator enforce it, and each is load-bearing. It is scoped to saves
deliberately: opening a local document names its id from places the coordinator
does not own — `formattedContent`, the children fetch, the collaboration room,
Options' delete, version history — and those are now gated too:
`EditorViewModel.isLocalDocument` covers the content and children fetches (and the
conflict discard), `EditorView` skips the collaboration room, and the Options sheet
hides version history while routing delete through its local branch. The enforcement
matches the invariant.

1. **`enqueue` holds the save.** The same park-the-save branch the conflict hold
   uses. Without it a keystroke PATCHes `documents/<local-uuid>/content/`, takes a
   404, and — a 404 being non-retryable — lands on `.failed`; `runSyncPass` skips
   `.failed` drafts, so the document would be wedged out of the very replay meant
   to create it. Write-ahead and latest-wins still apply; only `start` is withheld.
2. **`runSyncPass` skips it.** That pass GETs each draft's document before
   deciding, and its `.notFound`/`.forbidden` catch marks classic drafts `.failed`
   (waiting classic drafts are never deleted automatically). Skipping keeps local
   creates owned by the create replay, and the catch re-checks the same predicate
   so a local create is never marked failed as a missing server document.
3. **`releaseHeldSave` refuses.** One of the two paths that call `start` without
   passing through `enqueue`'s hold — reached from `clearResolvedConflict`, which
   the editor calls from five places — so releasing a hold on a local document
   would PATCH a nonexistent id straight into the `.failed`-then-skipped trap
   above. Its guard returns *before* the queued slot is cleared, so the held save
   is kept rather than dropped on the floor. (It now carries two further guards for
   the pending-attachment hold — see "A photo queued on this device" below — and
   every one of them returns before the slot is touched, for this same reason.)
4. **`finish`'s queued restart refuses.** The other such path: when a settled save
   drains its queued slot it calls `start` directly, re-applying the conflict hold
   — and now the pending-create one, for the same reason. Unreachable today (no
   save can be in flight for a local id), but it is the one place the invariant
   would otherwise be asserted asymmetrically, and the id migration is exactly the
   change that could make it reachable.

**`createLocalDocument(title:parentID:ownerUserID:)`** mints the record, writes a
**seed draft** (so the editor's existing `restoreLocalContent` precedence renders
it with no editor changes at all), and sets `.pendingSync` — nothing is syncing,
but the work is on the device, so the caption's "syncs when online" wording is
already correct. That state is re-seeded on launch, because `states` is in-memory
while the record is on disk.

**The seed draft carries no `DraftBaseline`, and migration must stamp one.** Nil
is the only honest value at mint time — there is no server state to descend from
— but a baseline-less draft routes to `draftSyncDecision` rule 3, the 120 s clock
tolerance. The instant the create POST lands, the new document's `updated_at` is
*now* while the draft's is however long ago the user last typed, which offline is
the entire point. Rule 3 would answer `.discardServerWins`, raising a false
conflict against the empty document the POST had just created.
So migration must stamp one before the draft is replayed — saying what the body
**descends from**, which is not always what was observed. Undiverged that *is* the
observed state: the create response on a fresh POST (where `markdown: ""` is provable,
because this device made the document a moment earlier) or a `formattedContent` fetch
on a resume (where it is not — see "A resume takes its baseline from
`formattedContent`" below). **Diverged, it must not be**: an offline body descends from
the empty document this device created, not from the co-author's, and stamping the
observation would hand rule 2 a proof that releases the migration's own conflict. See
step 2 of the replay for the full argument, and note the baseline is not the only
proof that has to be withheld.
`discardPendingWork` drops the record with the draft, or a replay would resurrect
what the user threw away. "Deleting a local document is purely local" holds only
while the record is **un-checkpointed**, though: once `syncedServerID` is set the
POST has landed and a real server object exists — while `isPendingCreate` is still
true — so that branch runs for exactly the case where it is false. See the delete-branch handling in the owed-work list below.

**And it takes the whole local subtree with it (2026-08-06).** Sub-pages created on this
device under a local document are its subtree exactly as they would be on the server, and
leaving them is not the conservative option: an orphaned record is listed by *nothing*
(no level is keyed by a dead id, and Home asks for `nil`) while
still holding a whole document body — and, worse, it is a record no gate holds any more,
so the replay would POST it under a dead local id, the probe would re-root it, and a
deleted document would come back in Home as a root. `discardLocalSubtree` is where that
happens, from **both** branches: the un-checkpointed one keyed on the id the caller
passed, and the checkpointed one keyed on `checkpointed.localID`, since a checkpointed
parent is met and deleted under its *server* id while its sub-pages still name the local
one. `hasPendingLocalChildren` resolves both ids for the same reason, and is what the
confirmation alert keys its extra line off — **answering for the cascade rather than for the
relation**. A sub-page created offline under an ordinary *server* document is an ordinary
record too (`addSubpage` mints one on any retryable POST failure), but deleting that document
takes neither branch: the sub-page survives, and the probe later re-roots it, per the residual
below. Announcing a deletion there would put a false sentence in a destructive confirmation,
so the predicate answers false wherever the cascade would not run.

**The *listings* do the opposite, and the difference is the point.** A checkpointed parent
has two ids at once, and for the whole window both are live: sub-pages minted before the
checkpoint name its `localID`, ones minted during it name the `serverID` (that is the screen
the user was on), and it is *asked* about under both — the editor's `documentID` is a `let`,
and an editor still holding the local id is itself one of the things deferring the
migration, so that pairing is the characteristic one rather than a rare one. So
`parentIDAliases` is a **union, never a substitution**, and both `pendingLocalDocuments` and
`pendingLocalDocumentsByParent` answer for every id a level can be known by. Resolving to
one id does not fix the blank level, it only moves it: mapping server→local hides the
during-the-window cohort, mapping local→server blanks the drawer for a screen still on the
local id. Both were tried, and each shipped the other's bug. Over-answering costs nothing
here, since the two ids never appear as separate nodes in one tree — the local row is
withheld exactly while the server one is available.

`hasPendingLocalChildren` and the cascade deliberately do **not** use it: they ask what a
delete would *take*, which is only ever the `localID` cohort, where the listings ask what a
level *contains*. Conflating the two is what put the false sentence in the confirmation.

Three ordering rules make it safe, all for reasons this document has met before:

- **Every record goes in one store write, the root's included** — `PendingDocumentCreateStore
  .remove(localIDs:)`. Each method there is a read-modify-write of a single blob, so a loop
  leaves states on disk in which part of a subtree is gone and the rest is not, which is the
  dangling-record resurrection above reached through a kill rather than a bug.
- **Records before drafts**, the same order the single-document delete already uses: a draft
  with no record is inert (only hitting 404 and marking failed if synced), where a record with
  no draft POSTs an empty document under its mint title.
- **A sub-page whose editor is open is re-parented to the root rather than deleted.** Every
  other record remover in the coordinator defers to an open editor, and this is the only one
  that would take a live screen's disk backing with it. Promoted rather than skipped, because
  a record left naming a deleted parent would be re-rooted by the probe anyway — just later,
  and without the screen surviving. Its own sub-pages stay with it. Unreachable through
  navigation today, since a parent's Options sheet can only open while the parent's own
  editor is topmost.

Two things it deliberately does not do. It issues **no server `DELETE`** for a descendant:
the dependency gate held every one of them back for as long as this parent's record
existed, which is exactly the window in which the cascade runs, so a descendant is provably
un-checkpointed. And it does not purge the content cache for them, for the same reason —
only a confirmed save or a fetch writes that cache, and neither is reachable for an id the
server has never seen. The walk itself is iterative and `visited`-guarded: it reads decoded
data, where the shape is a tree only by construction.

**Synthetic `Document`s never enter a persisted metadata cache.**
`localDocument(from:)` fills the server-owned fields with inert placeholders
(`path: ""`, `depth: 1`, `numchild: 0`) and claims only locally-true abilities
(update/partialUpdate — `move`, `destroy` and `childrenCreate` stay false even though all
three work on this device, because the affordances ask `isLocalDocument` **for that row**
first and then these abilities; the dictionary keeps its one meaning). Asking per row is not
a detail: a sub-page created here is exactly the row whose dictionary says no to all three,
so a constant `false` at the Subpages list or the Pages drawer took their Move and Delete
away (`EditorViewModel.isLocalDocument(_:)`, `PagesTreeViewModel.isLocalDocument(_:)`). A list load replaces its array *and* its cache
entry wholesale, so a locally-inserted row would vanish on the next fetch — lists
merge at **read** time via `mergedWithLocalDocuments(fetched:local:)` instead,
whose id de-duplication is a cheap guard against overlapping lists and
**not** a solution to the replay window — there the fetched row carries the
*server* id while a not-yet-torn-down record surfaces under its local one, so no
id filter can match them; `pendingLocalDocuments` withholds a checkpointed record
instead. It also overlays the draft's title, so a document renamed since it was
minted does not read "Untitled document" in every list.
`abilities.childrenCreate` is false, and it is read for **server** documents only: a
sub-page under a local parent works (it mints a second record, which the replay sends once
the parent has a server id), so every affordance adds `isLocalDocument ||` in front of it —
and where there is **no** row to ask at all, it now adds nothing: a missing source row hides
Add a subpage, Move and Delete alike, the same fail-closed reading the Share sheet's invite
makes. It stays false because this dictionary means one thing throughout: *what the server
would allow for this id*, and a `POST documents/{local-uuid}/children/` is a 404.

**Protection and permission are separate things, and conflating them cost the
content.** `isPendingCreate` is deliberately *not* origin-scoped: a record minted
against another server still names an id that would 404 here, and the holds exist
to stop anything addressing it. What origin decides is what may be **listed**
(`pendingLocalDocuments`) and, with the owning user, what may be **sent**
(`isReplayable`). The first cut scoped the holds themselves by origin — and
because `runSyncPass` walks *every* draft, a foreign record's draft had no hold
at all: the pass GET 404ed and marked it `.failed`, leaving a dormant local document looking
broken instead of preserved. Dormant has to mean no requests *and* no failure stamp.

The owning-user half exists because origin identifies the **server**, not the
**account**, and records survive sign-out by design: without it, user B signing
in to the same server inherits user A's unsynced documents. Listing and sending
share one `belongsToSession` test, because *showing* B another user's document is
the worse half of that disclosure — B's edits would land in A's document when A
signs back in. An unattributable record (nil owner) is kept and protected but
neither shown nor sent; `createLocalDocument` requires an owner, so nil can only
come from a future or damaged schema. The send side is checked by the replay,
which can await `/users/me/` — the coordinator is built before that returns.

**An undecodable store means the records are unknown, not absent.** The blob
decodes in one `try?`, so a schema slip would otherwise disarm every hold and let
the next sync pass mark offline-created classic documents `.failed` or stamp conflicts
onto them (nothing is deleted either way). `holdsUnreadableData` detects that case and
suppresses `runSyncPass`'s 404/403 refusal and `.discardServerWins` conflict stamp for
classic drafts (native drafts with `replica != nil` are marked `.failed` before that
guard) — leaving drafts untouched is recoverable.

Two things make that suppression real rather than nominal. The unreadable bytes
are **quarantined** to `dev.llun.Schrift.pendingCreates.unreadable` before the
live key is reused, because every read-modify-write here (`save`, `remove`) reads
through a `loadAll` that answers empty for a corrupt blob and would otherwise
`persist` straight over it. And the flag is **sticky**: it stays true while a
quarantine exists, since a clean live key on the next launch would re-arm those
branches against the classic drafts those unknown records owned. The cost is that
classic 404/403 refusals and legacy conflicts stop stamping on that device until the
quarantine is cleared; clearing it belongs with the recovery affordance below. Nothing reads the quarantined *bytes*
or clears the key — its mere existence is what keeps the suppression on.

**Four of these landed with the create UI** and are recorded here as done rather than
deleted, because the reasoning is what the next change needs: the signed-in user id is
persisted (`SignedInUserStore`, read-through, cleared when a login hands over its cookies, on sign-*in* and on sign-out — the handover being the moment a possibly-different account takes over, and a mere expiry deliberately keeping it so a transient 401 does not silently empty the local section; see §8); `EditorView` retains
and releases the editor registry for *every* document; the editor's fetches are gated on
`isLocalDocument`; and Delete handles all three states, issuing the server `DELETE` for a
checkpointed record via `syncedServerID(forLocalID:)`. What remains:

**Local documents reach the screen through two read-time merges, not one.** Home's root
list merges `pendingLocalDocuments(parentID: nil)`; the editor's Subpages section merges
`pendingLocalDocuments(parentID: documentID)`. The second is not symmetry for its own
sake: `appendChild` puts the new sub-page into the in-memory `subpages` — **never** the
children cache, which is per server but neither account-scoped nor cleared on sign-out, so a synthetic
persisted there reaches the next account's session (`load()` seeds `subpages` from it
synchronously, and `mergedSubpages` can only add, never withhold). A successful
`loadChildren` replaces `subpages` wholesale with the server's answer, which cannot
contain a document the server has never seen. Without the
merge the sub-page disappears on the next fetch — and if its replay parks (`.failed`, or
blocked for this build) it is unreachable from every list in the app while its body sits
on disk. The Pages drawer renders from the same cache and inherits the gap; it is
recorded below rather than fixed here.

**And a migrated document must not vanish from a live Home.** The replay drops the record,
so the local row is correctly withheld the instant it migrates — but the *real* row exists
only in the fetched array, which still holds the list from before the document was created.
Nothing else is sure to reload: `insertIntoListCaches` writes only the cache, the list's own
`.task` does not re-run on pop-back, and a foreground return reloads only a stale list.

**The refetch hangs off the migration, not off the triggers.** Pinning it to
`HomeViewModel.syncPendingDrafts()` covered only two of the four things that start a create
pass — `recoverDrafts` at launch and `releaseOpenEditor` when an editor closes do not come
through it, and the second is the designed completion path and the only one on iPad; an
overlapping trigger is coalesced into a no-op that returns before the migration happens. So
`migrateCreatedDocument` fires `onDocumentMigrated` instead, which covers every trigger by
construction.

It carries the **created document**, because a refetch alone is not enough: a fresh install
used offline first has no recents cache for `insertIntoListCaches` to write into (it refuses
to fabricate one), so a refetch that then fails would leave the row in no list at all. The
subscriber swaps the real document into its in-memory list first — never into the cache,
which stays the server's to fill — and refetches after. It fires **last**, after the terminal
`enqueue`: mid-function, a diverged resume has its draft on disk, its state `.idle` and no
conflict recorded yet, so a synchronous handler that enqueued there would full-overwrite the
co-author.

The callback is **single-subscriber**, which is trigger-independent but not
list-independent: a migrating *sub-page* refreshes Home, which never showed it, while the
editor's Subpages section and the Pages drawer keep their synthetic row. That is the
already-recorded ghost residual below, not a new one.

- **[LANDED — `SignedInUserStore`]** Persisting the signed-in user id. Listing and minting both require it, and
  it was only ever learned from `/users/me/` and stored nowhere — so launching
  offline yielded no user id at all, which is precisely the case the feature exists
  for. Failing closed is the right default, and `SignedInUserStore` now supplies the
  value: two of the three fetch sites persist it (`HomeViewModel.refreshSignedInUser`,
  driven from `RootView`, and `ProfileViewModel`). Still open is the third — the create
  pass's own `/users/me/` could read the persisted value instead, which would also make
  the replay work against a server that omits `id`.
- **[LANDED — `EditorView` retains for every document, released on view-model `deinit` so a tab switch cannot trigger the swap]** Wiring `retainOpenEditor`/`releaseOpenEditor` in the same change as the
  create UI — from `EditorView` itself, for *every* document, not only
  locally-created ones. The "+" case is the obvious one: it opens an editor
  immediately, so a missed retain makes the very first reconnect-while-typing the
  migration-under-a-live-screen case. But the `serverID` half of the guard is only
  live if an *ordinary* document opened from Home, Search or Shared retains too —
  that is precisely its motivating scenario, the user meeting a checkpointed
  document under its real id. Retaining only for local documents leaves that guard
  dead in the case it was added for. The shipped shape is a token released in the view model's
  `deinit` rather than a `@State` flag released on `onDisappear` — see above for why
  visibility is the wrong signal. A leaked retain is not harmless *within* a
  session: that document never replays while the caption says "syncs when
  online".
- **Deleting a *server* parent still promotes its local sub-pages to roots.** The cascade is
  scoped to a parent that is itself a pending-create record, which is the only case where
  deleting is purely a local act. A sub-page created under a synced document whose parent is
  then deleted takes the pre-existing route instead: the replay's `createChild` 404s, the
  probe 404s, and it is re-rooted — placement lost, content kept, which is the trade that
  path was designed around. Closing it means the delete flow learning to ask the coordinator
  about local children of a *server* id, and deciding whether re-rooting or deleting is the
  kinder answer when the user never saw those sub-pages listed.
- **A sub-page whose parent is permanently stranded is stranded with it.** The dependency gate
  is unconditional, so a parent parked by `replayBlockedAt`, by a terminal `.failed`, or by
  belonging to another account holds every descendant behind it — invisible in Home (they are
  not roots), reachable only through the parent's own editor, bodies safe on disk. This is the
  same shape as the revoked-parent item below and wants the same affordance; note it also
  costs one `/users/me/` per trigger, since the pass's cheap pre-flight gate stays permissive
  and cannot see that the only sendable-looking records are gated children.
- **A local sub-page under a parent whose access is revoked is stranded with no route.**
  The replay's `createChild` 403s, the parent probe 403s too (terminal, since only a *404*
  promotes to root), and the record goes `.failed`, which `runCreatePass` skips — `init`
  re-seeds `.pendingSync` each launch, so it retries and re-fails forever. Meanwhile
  `pendingLocalDocuments` filters on `parentID`, and Home asks for `nil`, so the child
  appears in no top-level list; its only route is the parent's editor, and once a successful
  Home fetch overwrites the list cache there is no row for the parent either. The body is on
  disk, correctly protected from every delete path, listed nowhere and never sent. Closing it
  means either promoting to root on a *terminal* parent failure (not just a 404) or giving
  the stranded record a visible affordance — the same recovery this list already owes for
  `replayBlockedAt` and a permanently-`.forbidden` resume.
- **`finishMigration`'s checkpoint re-check ships unverified.** `guard
  pendingCreates[localID]?.syncedServerID == serverID` distinguishes itself from the older
  existence check only in one shape — a resume in flight, `discardPendingWork`'s open-editor
  branch clearing the checkpoint mid-await, and the editor released before the fetch returns
  — which no test stages. Accepted rather than blocked because the asymmetry runs the safe
  way: the guard can only cause an *earlier return*, and every early return in that function
  is lossless by construction (record survives, both bodies stay on disk, the next trigger
  resumes or starts over). A bug *in* the guard cannot lose content; only its absence can.
- ~~**The Pages drawer has no read-time merge**~~ — **landed 2026-08-06.**
  `PagesTreeViewModel.rows` now flattens over `mergedChildren`, which folds the
  session-scoped `pendingLocalDocumentsByParent` into the loaded levels at read time (never
  into `children` or the cache, for the reasons `EditorViewModel.appendChild` records). A
  page created in the drawer survives a view-model recreation and a successful level refetch.
  The disclosure rule gained a second, additive clause with it — `numchild > 0` **or** a
  level we already hold — because a synthetic carries `numchild: 0`, as does a synced
  document whose only children were created here, so both drew as leaves with no way to open
  them.
- **The replay's own child insert does not invalidate an in-flight fetch.**
  `insertIntoListCaches` bumps neither `childrenGeneration` nor `PagesTreeViewModel
  .mutations`, so a `listChildren` issued before the migration can land after it and
  overwrite the level — losing the *real* child, the mirror of the guard `appendChild`
  already carries for a local one.
- **A live parent editor keeps the ghost child row after migration.** The cache is purged,
  but the parent's in-memory `subpages` is not, and nothing refetches while it stays on
  screen. Tapping the stale row opens a dead local id and reports "no longer available" for
  a document that just synced.
- **[LANDED — all three states] Deleting a local document**, which is two changes that must land together:
  `OptionsViewModel.delete()` short-circuiting for a pending-create id (it
  previously always called the server, which 404s) and the Options sheet hiding the
  rows that address a server copy. `abilities.destroy` was expected to flip to true
  alongside, and deliberately did not: the surfaces ask `isLocalDocument` **before**
  `abilities.destroy`, so flipping it would change no behaviour while costing the
  dictionary its one meaning, *what the server would let you do with this id*, which is
  nothing. And
  that branch is load-bearing, since `discardPendingWork` is what makes the
  replay's mid-POST delete guard fire. **And it needs a third piece: when the
  record carries a `syncedServerID`, the branch must issue the server `DELETE`
  too.** The checkpoint means the document *exists* server-side, so a purely local
  delete leaves it there — it reappears in Home on the next list fetch, with
  nothing on the device that knows about it. That is what
  `syncedServerID(forLocalID:)` is for: `isPendingCreate` returns a `Bool` and stays
  true for a checkpointed record, so it cannot answer "is there anything on the
  server to delete". A failed server `DELETE` leaves the record intact, since it
  still names a live document and discarding the local trace would strand it. (The **inbound** direction is already handled: a delete arriving under the
  *server* id clears the record and the local draft itself, since that path is
  reachable through today's Options sheet and would otherwise resurrect the
  document on the next replay.)
- **Reconciling `HomeViewModel.createDocument`'s work-offline branch with the
  never-fabricate rule.** **[LANDED]** It used to do `cache.loadRecentDocuments() ?? []` and save the
  result, which is exactly the one-row fabrication the replay's own insert refuses —
  a first fetch that failed then renders one row, no skeleton, and
  `isCurrentListKnown = true`. Pre-existing and untouched here (the rule as documented
  is scoped to the replay), but the create UI rewrites that method for the local-create
  fallback, so it should be fixed in the same change rather than propagated.
- **[LANDED — `onDocumentMigrated`]** Repopulating a *live* Home after a migration. The replay's list-cache insert feeds
  the next Home construction and the work-offline read — the only two places
  `HomeViewModel` re-seeds from the cache — but an online `load()` overwrites from the
  network and the reconnect edge calls `syncPendingDrafts()` without `load()`. Once the
  read-time merge is wired, a live Home loses the row when `removePendingCreate` runs and
  regains it only on the next successful fetch.
- **[LANDED — `observeListsOutdatedByLandedSave`]** The lists after a save lands that they cannot see for themselves. Three cases, one fan-out (`finish` announces, Home and `SharedViewModel` subscribe with themselves as the weak owner): a **replayed offline push**, whose reconnect `load()` races the replay's PATCHes (unstructured `start` tasks that outlive `syncPendingDrafts()`) and re-caches the pre-push list — `runSyncPass` marks the ids it enqueues (`replayedPushes`), the mark is set only when the save actually started and dropped by `discardPendingWork`; a **confirmed save that changed the title the server was known to hold**, because the lists are fetched when the editor's path shrinks or the selection moves — before the editor's queued title save lands — and nothing reloaded after it; and **any landing for a page no editor has open**, which nothing on screen would notice. Home runs a debounced (300 ms) silent `load()`; the Shared list marks itself stale and reloads at once when it has been loaded (the Mac sidebar keeps it beside the editor), and that sidebar's page tree refetches its expanded levels. Like the migration reload, this silent `load()` can supersede an in-flight pull-to-refresh; it no longer wipes a visible load error on its own — the load error clears only on a successful load, an offline result, a new error, a dismiss, or a user-initiated refresh. An ordinary autosave of an open page that keeps its title fires nothing, so typing causes no list reloads.
- **[LANDED — `EditorViewModel.isLocalDocument` gates all four fetch paths]** Gating the editor's fetch on a pending-create id. `EditorViewModel.revalidate`
  404s on a client-minted id and calls `becomeUnavailable`, which clears
  `hasLoadedContent` — so every local-document caption cell is suppressed and the screen
  reads "no longer available". Nothing is lost (the teardown flushes first, the draft
  survives, and `releaseHeldSave` refuses on `isPendingCreate`), but the create UI gates that fetch via `EditorViewModel.isLocalDocument`, without which a
  locally-created document would be unusable the moment it is opened.
  Recorded in `isPendingCreate`'s docstring and [`standards/editor-save.md`](standards/editor-save.md); it belongs in this list too.
- **`discardPendingWork(localID)` is less thorough than its server-id twin.** On a
  checkpointed record it takes the `isPendingCreate` branch and removes only the local
  draft, leaving a `serverID` draft and its id-keyed maps behind — where the
  `checkpointedRecord(forServerID:)` branch sweeps both. After the server `DELETE` the local-delete branch issues, the record goes and the stray draft only hits 404/failed, so the local-delete branch should square the two.
- **Carrying a rename through the adopt-the-server branch.** Since `postedTitle` landed,
  the code *can* prove a local rename is newer than the name the server learned — the
  evidence objection that justified writing nothing there is spent. What still blocks it is
  scope: a title PATCH from that branch is an unowned `Task` outside the coordinator's
  ordering bookkeeping, which is what made the first attempt a defect. The residual is that
  a provably-newer rename is dropped for a document whose body is being adopted wholesale.
- **The adopt branch can discharge a conflict a live, dirty editor recorded.** Its
  justification is that it "has just removed every local trace for that id" — false when the
  local trace is an unflushed dirty screen. **[LANDED — `EditorView` retains for every document]** Before that wiring, a user could open
  the checkpointed document under its *server* id, type, have `apply`'s dirty branch record a
  conflict in memory (no draft yet, so nothing on disk), and then have a reconnect run the
  migration straight through every guard: the seed draft's empty body sets `willAdoptServer`,
  the conflict is discharged, and the pending autosave full-overwrites the co-author. The
  retain/release wiring below is what closes it; recorded separately because the consequence
  named there is mid-swap edit loss, which is not this.
- **[Implemented in this checkpoint] `PendingDraftStore` quarantine.**
  The all-or-nothing decode still treats unknown drafts as unknown, and
  `runCreatePass` holds rather than POSTing empty bodies. Both `save` and `remove`
  now retain unreadable bytes before replacing the live key, including successive
  distinct corruptions. `holdsUnreadableData` stays true across healthy writes and
  relaunches until explicit recovery can decode and merge every retained blob.
  Optional-on-decode additions remain required. Recovery callers must recreate
  the coordinator so recovered conflict stamps are rehydrated; recovery UI is
  still owed. See the persistence checkpoint above for the current API and tests.
- **An escape for a checkpoint that keeps 404ing with work under its server id.** The
  start-over now declines while a `serverID` draft survives, so a genuinely deleted
  document leaves the record checkpointed indefinitely: three GETs plus a `/users/me/` per trigger — four, once `runSyncPass` also fetches the surviving draft's document, the body on
  disk, nothing clearing it and no way to see it. That is deliberate — the alternative
  strands the draft failing under a dead id while re-POSTing a duplicate — but it is the same shape as the `.forbidden`
  resume below and wants the same affordance: surface the stranded body and let the user
  keep or discard it. Until then the escape is manual (resolve the conflict, or discard the
  document, which the create UI now can).
- **A retry or discard for a record whose create response we could not read**
  (`replayBlockedAt`). The stamp is scoped to the build that set it, so shipping a
  fix recovers the record on its first launch, and a later successful POST clears it
  outright (that proves the block spent) — but *within* a build nothing clears
  it, and the server-side twin the failed POST may have created stays orphaned
  either way. The same affordance owes a discharge for a record whose resume keeps
  taking a `.forbidden`: it is checkpointed, so `pendingLocalDocuments` withholds
  it, leaving a body that is invisible in every list and unpushable.
- ~~**The create replay**~~ — **landed 2026-08-01**, see below.
- **A recovery affordance, or a bounded retention policy, for records that can
  never be replayed here** — another account's, or an unattributable one. Their
  content is protected, but they are invisible, unsendable, and not deletable
  through any UI, and they hold a full document body in UserDefaults indefinitely.
  The same affordance owes a way to clear a
  **quarantined** blob, whose bytes are written once and never read or removed —
  and whose mere existence keeps 404/403 refusal and legacy conflict stamping suppressed on that device.

### The create replay (2026-08-01)

`runCreatePass()` runs **inside** `syncPendingDrafts`'s coalesced loop, immediately
before `runSyncPass`. Note what that ordering does and does not buy: a *successful*
migration ends in an `enqueue` that `runSyncPass` then skips — undiverged it went
straight to `start` and set `inFlight`; diverged it is parked in `queued` behind the
conflict hold; and the adopt branch returns before enqueueing at all. Either way the
pass is not the one pushing it. What the
ordering serves is a migration the server-id guards **deferred**: `runSyncPass`
clears the draft standing in its way, so the next trigger can complete it. It
deliberately has **no triggers
of its own**: sharing the funnel is what makes two overlapping reconnects unable
to POST the same record twice.

It asks `/users/me/` once per pass, and only when there is work — `isReplayable`
needs the account, and this is the layer that *can* await it. A failure (offline,
or a server that omits the id) simply leaves every record unreplayable, which is
the right answer rather than a reason to guess.

Per record, in `createdAt` order: skip anything whose **parent is itself still
pending** (below), skip anything `.failed` (a retry the user can see), skip anything
whose editor is **open** (below), then POST — `createChild` for a sub-page,
`createDocument` for a root.

#### Ordering two dependent creates (2026-08-06)

A sub-page created under a document this device has also not sent yet names that
document's **client-minted** id in its own `parentID`. POSTing it would address
`documents/{local-uuid}/children/`, take a 404, send `handleCreateFailure` to probe
the parent, take a second 404, and **silently re-root** a document the user filed
deliberately. That is why children of unsynced parents were out of scope; two small
pieces close it.

**The gate.** `runCreatePass` skips any record whose `parentID` names a record still
in `pendingCreates`. It is keyed on `isPendingCreate`, which stays true through
checkpointing, so the child waits for the parent's **full migration** — the migration,
not the POST, is what repoints it.

**The rewrite.** `migrateCreatedDocument` walks the mirror for records naming this
`localID` and repoints each at the server id, immediately **before**
`removePendingCreate`. Because the pass re-reads every record from the mirror, the
gate opens on a later iteration of the *same* pass: a parent and its sub-pages replay
in one go, to any depth.

**Why that order, and not the other.** Each `updatePendingCreate` is its own whole-store
write, so a parent with N sub-pages means N+1 writes and a kill can land between any two.
The property is therefore not that the window is small — it is that **the record's
presence is what gates every child, whatever subset of the rewrites has landed.** Record
still present ⇒ every child is still gated, rewritten or not, and the next pass redoes the
migration from the checkpoint. Record gone ⇒ the loop ran to completion, so every child
names a live server id and `POST documents/{serverID}/children/` is valid, the checkpoint
being what proves that document exists. Neither is lossy. The reverse order breaks exactly
that, admitting a state where the record is gone while a child still names the dead local
id with nothing gating it — the silent re-root above, reached through a kill instead of a
bug.

**`allCreates()`' oldest-first order is now an optimization, not a correctness
property.** Its own doc comment already warned against building ordering on it (the
pass `continue`s past skipped, blocked and failed records). Correctness comes from the
gate; the order merely means the common case completes in one pass instead of one level
per trigger. A clock change that reverses two records costs a trigger.

**What a waiting sub-page inherits.** Every reason the parent is held holds it too, and
each clears the same way the parent's does:

| Parent | Sub-page | Clears on |
|---|---|---|
| POST failed retryably | gated | the next trigger; chains in the same pass |
| `.failed` (rejected on the merits) | gated | a relaunch — `init` re-seeds `.pendingSync` |
| replay-blocked (build-scoped) | gated | a build that can read the create response |
| editor open | gated | `releaseOpenEditor` kicking the funnel |
| checkpointed, migration deferred | gated | that deferral's own escape |
| foreign / unattributable | gated, and itself unreplayable | the owner signing back in |

In every one the body stays on disk and protected: this costs a sub-page its sync, never
its content. The one real cost is that a **permanently** stranded parent strands its
sub-pages with it — the same recovery already owed for the parent alone.

**The order of what follows is the safety property.**

1. **Persist `syncedServerID` first.** The backend offers no idempotency key, so
   the only thing standing between a process death and a duplicate document is
   this write landing before anything else. A record found already checkpointed
   skips the POST and resumes at migration — at worst one empty duplicate, never
   duplicated content.
2. **Stamp the baseline — for what the body *descends from*, which is not always what
   was observed.** Stamping one is mandatory, not tidy: see the seed-draft paragraph
   above. Undiverged, it is the server state the caller actually observed (the create
   response on a fresh POST, where the empty body is provable; a `formattedContent`
   fetch on a resume, where it is not). **Diverged — the server has a body we have
   never seen — it must not be**, because ours descends from the *empty document this
   device created*, not from theirs. Claiming otherwise hands `draftSyncBodyDecision`
   rule 2 a proof (`serverUpdatedAt <= baselineDate` is trivially true of the state it
   was copied from), so the next revalidation answers `.push(.descendsFromBaseline)`,
   `releaseConflictIfProven` clears the conflict recorded a step later, and the
   held save full-overwrites the co-author — *by way of* the conflict meant to prevent
   it. It is also the advance `resolveConflictKeepingLocal` performs as the user's
   **answer**. So the diverged baseline carries a `nil` clock and an empty body: both
   honest, and together they reach rule 2's `.conflict` while staying non-nil so rule 3
   can never discard. **But the baseline is not the only proof that has to be
   withheld.** Rule 1 (`serverHoldsOurLastPush`) is consulted *before* rule 2, and
   `enqueue` stamps the draft's `lastPushedMarkdown` from
   `lastConfirmedPushMarkdown[serverID]` — which can hold the very body just conflicted
   against, since a checkpointed document is met under its *server* id and the user's
   save there may already have landed. The diverged path therefore clears that map entry
   too; without it the honest baseline is never even reached and the held save
   overwrites the co-author anyway. The general rule this leaves: **the migration must
   withhold every proof, not just the baseline.** (One benign exception to "every
   re-evaluation": a co-author who *empties* the document before the user answers makes
   rule 2's body tiebreak match `"" == ""` and release — their deletion is undone, but
   the server held nothing.)
3. **Move everything keyed by the id**: the draft, `states`, **`queued`** (a copy of
   the user's newest keystrokes; hygiene rather than a rescue, since for a pending
   create it always agrees with the draft — `enqueue` write-ahead-saves from the same
   `save` it parks, and no save is ever in flight to make them diverge),
   `settledSaves`, `lastConfirmedPushMarkdown`,
   `knownServerTitles`, and a defensive content-cache purge. The draft is
   **written under the new id before it is removed from the old one**: these are
   synchronous statements, and in between the body is on disk **twice** — which is
   the point. The *reverse* order is what would leave a death with the draft removed,
   the replacement unwritten, and the server holding the empty document the POST just
   made. Writing first means no instant exists where the content is on disk nowhere.
4. **Insert into the list caches** under the real id, so the document does not
   drop out of Home between the POST landing and the next successful list fetch.
   **Neither cache is ever fabricated**: `nil` (never fetched) is deliberately
   distinct from `[]` (fetched and empty) — `HomeViewModel` and the tree read
   exactly that to decide whether the list is *known* — so an insert happens only
   into a level that has actually been fetched. Fabricating one would make a
   sign-in whose first fetch failed render a single row, no skeleton, and
   `isCurrentListKnown = true`, as though the server held one document. And the
   recents insert is **roots only**: a sub-page belongs to its parent's level,
   while Home's list is fetched without a parent filter, so whether a sub-page
   appears there is the server's answer to give, not ours to assume.
5. **Remove the record last**, because it is what keeps the holds in force.
   Dropping it first and dying would leave a draft under a dead local id that the
   very next sync pass GETs, 404s, and marks `.failed`.
6. **Enqueue the content** under the server id. Undiverged, it is now an ordinary
   document with an ordinary queued edit and rule 2 sees a server no newer than the
   baseline just stamped. Diverged, the baseline deliberately proves nothing, so the
   same enqueue is parked by the hold the conflict record engaged a step earlier.

**Deferring while a screen is open.** `retainOpenEditor`/`releaseOpenEditor` keep a
refcount, and the replay skips any document held there. Migration re-keys
everything, and `EditorViewModel.documentID` is a `let` captured by four sibling
view models and by the pushed `NavigationPath` values — an open screen cannot
follow the id and would keep writing drafts under one the holds no longer cover.
Deferring makes mid-swap edit loss *unrepresentable* rather than merely unlikely.
Releasing the last hold kicks the funnel — for a pending-create id or a checkpointed
server id — so popping back on iPhone syncs immediately. The accepted cost: an iPad
split-view editor left selected defers that document until it is deselected or the app
relaunches. `EditorView` retains on appear — and releases when the view model is
**deallocated**, not on `onDisappear`, which fires on mere invisibility — for **every**
document rather than only locally-created ones — the server-id guards' motivating case
is an ordinary document opened from Home whose id a checkpointed record is about to
migrate *onto*. Releasing on disappearance let the replay re-key a document whose screen was
about to return: the editor then held a dead id, took a 404 teardown, and enqueued
post-return keystrokes against an id no hold covers, which the next launch's sweep
marked `.failed`. The accepted cost of the fix is broader than the iPad case named below — any
editor left pushed in a tab's stack holds its document until the user pops back, which
kicks the funnel. Bounded by user action, not by connectivity.

**Everything that can change during the await is re-checked after it — and a boolean is
not enough.** The fourth thing that can change is a save for the *server* id that starts
**and settles** inside the resume's fetches: it leaves `inFlight` and `queued` nil *and*
removes its own draft, so every point-in-time guard passes while the body just read is
already stale. The resume therefore snapshots `saveMarker(documentID:)` before its first
fetch and bails on `mayPredateSave` — the same instrument, and for the same stated reason,
that the editor's revalidation uses. Without it the migration pushed the older local body
over content the user had just seen confirmed as saved, silently. The pass
awaits `/users/me/` and then a POST per record, and the main actor is reentrant
throughout — so before migrating it re-reads the record from `pendingCreates` (a
delete during the POST must not be undone: acting on the stale copy would POST a
document the user threw away and orphan it server-side — it would *not* resurrect
the record, which every `updatePendingCreate` on that path already guards) and re-checks
`hasOpenEditor` (a screen opening during the POST is exactly the case the
deferral exists for). The **editor** re-check bails after the checkpoint is
persisted, so the next pass resumes at migration.

That makes the **editor** bail genuinely free. The **delete** bail is not, and the
difference is worth stating: the POST has already landed, and the record is
deliberately *not* written back (writing it would resurrect what the delete
removed), so an empty document is left on the server that nothing on this device
references any more. Accepted for now, and it is why the local-delete branch issues a server `DELETE` whenever `syncedServerID` is set — otherwise a document the
user deleted reappears in Home after the next list fetch.

**The two re-checks above are keyed on `localID`; everything the migration writes
is keyed on `serverID`** — and closing that gap needs its own guards. Once a record
is checkpointed, `pendingLocalDocuments` withholds it, so the local row disappears
and the *server* document comes back in an ordinary list fetch, indistinguishable
from any other. The user can open it, type, and have a save on the wire, all under
the server id, while a migration that only asked about the local one would
overwrite that draft (dropping its `lastPushedMarkdown` and conflict stamp),
replace its `queued` keystrokes, and record a conflict against an in-flight save —
which the conflict invariant forbids outright. So the migration also defers while
the server id has an open editor, an in-flight or queued save, or a draft that is
provably the user's (a draft under the server id is *ours* only once the local one
is gone, which is exactly what defines the partial-migration window). Deferring
clears itself only for the **both-drafts** guard, where the same pass's `runSyncPass`
pushes that draft and `finish` removes it. The `inFlight`/`queued` guard is not cleared
by the pass — `runSyncPass` skips a document with either set, so `finish` alone drains
them. The migration itself waits for the *next*
trigger, though — `finish` does not kick the funnel and the `repeat` loop only
re-runs when `needsAnotherSyncPass` is set — so it is a foreground, a reconnect, or
an editor release that completes it. Releasing an editor on the **server** id kicks
the funnel too, which is why that case doesn't wait for an unrelated foreground.
Two shapes do *not* clear themselves: a draft whose push was rejected on the merits
(`.failed`, which `runSyncPass` skips) and one behind a recorded **conflict**, which
waits on the user answering the pill and — unlike the in-memory `.failed` — is
persisted on the draft, so it outlives relaunches and is the more durable of the two.
A `queued` slot on its own is not one of them: filled behind an in-flight save,
`finish` drains and starts it, and the obstruction goes with no trigger; the
self-perpetuating queued slot *is* the conflict hold, already counted. Both bodies
stay on disk throughout, so this costs the local document its sync, never its
content.

A death **between** the migration's two draft writes leaves *both* drafts present,
and the discriminator reads that as the user's — so that window is now deferred
rather than migrated. It recovers the same way: `runSyncPass` pushes the server-id
draft, and a later trigger migrates.

**An empty local body is never offered as a conflict.** If the migration finds
nothing on this device and content on the server, the local side has nothing to
contribute and arming the pill would offer a "Keep my version" that PATCHes `""`
and wipes the document. It adopts the server instead — drop the draft, enqueue
nothing, **reset `states[serverID]`** (as `resolveConflictKeepingServer` does for the
same transition — left at `.failed` the editing surface keeps a live retry whose
`saveNow` would PATCH the server's own re-fetched body back, re-encoded), and
**release any conflict record on the way out**, since with every local
trace for that id gone a rehydrated record would park every future save behind a pill
with nothing left to ask. The state is reachable: the body chain falls back to `""` when the queued
slot, the local draft and the partially-migrated draft are all absent, which a
death inside the migration plus an intervening `runSyncPass` produces. But the
ordinary route there is a source that is **present and empty**, not absent:
`createLocalDocument` writes a seed draft with `markdown: ""`, and a rename before
the replay fills `queued[localID]` with an empty body too — so a document created,
renamed and never typed into arrives with the first source populated. **The test is canonical
emptiness, not absence**. Tightening it into a nil check would let precisely that
document fall through to `enqueue`, arming the very "Keep my version" wipe the branch
exists to prevent. (The conflict check would fire and the enqueue would take the
hold, so nothing is PATCHed unasked — the damage is offering a destructive choice
against a document the user has no local version of.) A **raw** `isEmpty` fails the
other way: a body of `" "` is raw-non-empty and canonically empty, so it skips this
branch and arms the same wipe with whitespace as the local version.

**The title is adopted with the body; nothing is written back.** Two attempts at
preserving a local rename here were both wrong, and the reasoning is worth keeping.
Pushing the server's own markdown back to carry our title re-encodes it through
`MarkdownYjs`, where anything the editor cannot model (a co-author's table, nested
list, raw HTML) is an `.unknown` block that round-trips as one literal paragraph per
line — so "pushes the body back unchanged" is true of the markdown text and false of
the stored document, and it would be the app's only full-overwrite of content no
local user authored. A title-only PATCH avoids that but fails differently: **nothing
here can show our title is the newer one.** It falls back through the draft to the
server's own title for a never-typed-into document, so there is nothing local to
assert **for a document that was never typed into**. That last clause is what the
first draft of this section missed, and the code comment on the adopt branch now
says so outright: once `postedTitle` records what the POST actually sent, a local
title differing from it *is* evidence of a rename made here, and the branch has it.
So the residual is narrower than "recovering it needs evidence this branch does not
have" — the evidence exists, the adopt branch simply does not act on it yet, and
carrying a provably-newer local rename through the adopt is recorded as owed below.

**Failures never strand content.** Transport/5xx/rate-limit and `.sessionExpired`
leave everything for the next trigger. A sub-page whose parent is gone or no
longer ours is **promoted to a root** and retried — placement is recoverable by
the user, a lost body is not — but only on *evidence*. A `403` on a POST is not
only "the parent isn't yours": it is also what Django answers for a bad `Origin`
(the capitalised-host bug), and an HTML `404` is not proof a route is absent,
since a proxy can serve one for a path it swallowed. So the parent is **probed**,
and its answer decides. Every outcome has exactly one end state. Root and sub-page differ in exactly the two
rows the probe exists for — `.forbidden` and `.notFound`, where a root has no parent to
ask about — and nowhere else:

- **gone (404) ⇒ promote.** The one answer that justifies re-parenting, which this pass
  cannot undo — the old parent is stored nowhere. (Since the Move feature landed the *user*
  can re-file the document afterwards; nothing automatic knows where it belonged.) Never a
  bare 403: an ancestor-access recompute 403s transiently and would 403 the create too,
  so the pair is one transient seen twice rather than corroboration — the same rule the
  resume path states for the same evidence.
- **403 ⇒ terminal `.failed`.** The server answered, just not dispositively, and the
  create error is non-retryable, so it still owes an end state. Without this the record
  paid a POST plus a probe on every reconnect, foreground and launch, forever, with the
  caption reading "syncs when online".
- **reachable ⇒ terminal `.failed`.** The failure was about the create itself, which is
  how the root path treats the same error. `abilities.childrenCreate` is deliberately
  **not** consulted *here*: the replay must not treat "the server never said" as "the
  server denied", and both readings reach the same terminal outcome anyway — consulting it
  would buy a distinction the code does not act on. (The UI's Add a subpage *is* gated on
  that field, where the false negative costs an affordance rather than a document.)
- **unanswerable (transport, 5xx) ⇒ retry.** "I couldn't ask" must never read as "it
  isn't there".

**`.routeNotFound` returns before the probe, root or sub-page.** A missing route is a
fact about the server, not this document, and the probe cannot speak to it either — it
tests `documents/{p}/`, a different path from the one that 404'd. Scoping that return to
roots parked every offline sub-page for the session whenever a proxy swallowed the
children route during a deploy, while an identically-affected root recovered on the next
trigger.

Anything else rejected on the merits sets `.failed`, which the pass skips and a relaunch
retries once — note that is *not* the reading surface's
"tap to retry", which cannot reach a local document whose content is parked in
`queued`; a create-specific affordance belongs with the UI.

**One rejection is the exception, and it is persisted.** A `.decoding` failure on the
create arrives *after* a 2xx, so the server very likely built the document and we
merely could not read the response — and no checkpoint could be written either (the
id was in the body that failed to decode). "Very likely", not certainly: `.decoding`
proves the response was 2xx and unreadable, and a gateway answering `200` with an
HTML body created nothing. Blocking is still the right default, because a duplicate
is unrecoverable where a delayed retry is not — which is exactly why the block is
scoped to a build rather than made permanent. The in-memory `.failed` rule is exactly wrong there,
because `init` re-seeds every record to `.pendingSync` — a free retry for a
validation 400, but for this one, a fresh POST on every launch that abandons the
document the last one built. This is not hypothetical: [`standards/networking.md`](standards/networking.md) records
`is_favorite`-as-required-`Bool` failing every create after the server had already
made the document, "quietly littering the server with them". So a decode failure
stamps `replayBlockedAt` on the record, which the pass skips. The record stays
protected but inert until a later POST succeeds, which clears the stamp. **And within
that build the surface actively promises the sync it cannot do**: `init` re-seeds the
state to `.pendingSync`, so the caption reads "Saved on this device · syncs when online"
with a retry `saveNow` no-ops. A
retry/discard affordance within the same build is still owed
with the create UI.

**A resume takes its baseline from `formattedContent`, not `document`** — it calls
both, but the latter carries no body, so using it for the baseline stamped
`markdown: ""`, asserting the server was empty when nothing had checked. That
false baseline would have misled every later `draftSyncDecision`. Note this is about
the **undiverged** stamp: a diverged resume deliberately carries `markdown: ""` with a
*nil clock*, which is the opposite thing — a checked "our body descends from the empty
document we made", not an unchecked assertion about the server, and it is what makes
the conflict survive re-evaluation. An unchecked `""` is provable only on the
fresh-POST path, where this device created the document a moment earlier.

**The `document` call goes first, and is allowed to fail.** It feeds only the list
caches, and ordering it that way is load-bearing twice. It must not sit *between*
reading the server's body and acting on that reading — a full round trip is
hundreds of milliseconds in which a co-author can save, and the conflict check
below would then be deciding from a body the server no longer holds. And its
failure must never discard the checkpoint: a transient 403 there would send the next
pass off to POST a *second* document, orphaning the first along with anything
written into it. So it is a `try?`, and an absent `Document` simply means the
document waits for the next ordinary list fetch.

**And a resume that finds a body does not push over it.** Between the checkpoint
and the migration the document is live and editable on the web, and
"checkpointed but not migrated" is a state to design for (previously crash-only) — so a co-author, or the same
user on another client, can have written to it. The migration's `enqueue` goes
**straight to `start`** (the record is gone by then, so nothing holds it), which
would silently full-overwrite that body. So when the server's markdown differs
from ours — compared canonically, since ours has been through the parser and the
server's has not — the migration records a conflict first, and the ordinary
enqueue-hold and pill ask the user. Inert on the fresh-POST path and on the
overwhelmingly common empty-server resume.

(**Local-title-wins is now conditional** — it applies only when the local side renamed
*since the server learned the name* (`postedTitle`), so a rename made under the server id
during a deferral is kept rather than reverted. The residual is the both-renamed cell,
where local still wins. What follows is why the *scope* of that residual is acceptable.
It is **not** justified by "this device made it, so there are no
co-authors" — that was the tempting argument and it is wrong: accesses are
ancestor-aware, so a sub-page under a shared parent has co-authors from birth, and
the same user on another client is not a co-author at all. It is justified by
scope: only the *title* is resolved that way, across a window that is normally
microseconds, while the body is protected by the conflict above. The residual is
that a rename made elsewhere during a deferral is reverted.)

**A resume whose document is gone drops its checkpoint.** Retrying that GET
forever would leave the document in no list (a checkpointed record is withheld
from `pendingLocalDocuments`) and never pushed — unreachable by every route the
app offers. Clearing `syncedServerID` lets the next pass create it afresh — **but
only once nothing is left under that server id** (below): with a draft still there,
the clear would disarm the very suppression protecting it, so the checkpoint stays
and the record re-asks instead. Where it does clear, the residual is the one a
spurious 404 always carried — a re-POST that orphans a document still alive on the
server — now narrowed to the case where no local body is at stake.

**A migration releases a conflict only when it has *proved* it moot.** `init` rehydrates a
conflict from a persisted stamp, so a migration can meet one for the server id with nothing
else clearing it — `recordConflict` fires only on the diverged arm, `clearResolvedConflict`
only on the adopt one — and the enqueue that ends the migration would then park, `runSyncPass`
would skip the document, and it would self-perpetuate until the user happened to open the
editor. So the undiverged path discharges it, but **on equality only**
(`canonicalServer == canonicalBody`), never on `!diverged`. The difference matters: equality
proves the record is moot, since a conflict is recorded because the two differed, so the
enqueue is a content no-op. The other arm — an empty server against a non-empty body — proves
nothing, because `serverMarkdown` is `formatted.content ?? ""` (a response carrying no body is
indistinguishable from an emptied document) and nothing compares the observed `updated_at`
against the stamp. Releasing there would discharge a pill the user was already shown and then
immediately full-overwrite the co-author. `diverged`'s empty-server carve-out is a trade
accepted for *detection*; it does not extend to discharging a persisted hold.

Two honest qualifications. **Equality means non-empty equality** — `willAdoptServer` above
requires a non-empty server, so a *both*-canonically-empty state reaches this line, where
`"" == ""` holds only because of the same `?? ""` fallback, and releasing there would push an
empty body unheld. And **keeping the hold on the empty-server arm buys a delay, not a
decision**: that arm is undiverged, so the baseline stamped is the undiverged one, and the
next revalidation hands rule 2 a proof trivially true of the state it was copied from,
releasing the record and the save with it. No baseline avoids that — a `(nil, "")` one meets
rule 2's body tiebreak against an empty server too. It is still the right call here, because
the release this branch declines is the one that would push *immediately*, unheld, from a
background pass with no screen open.

**A third suppression protects the server-id half.** `isPendingCreate` is keyed on the
*local* id, so it does not cover the draft the migration writes under `serverID` before
removing the local one — and in that window that draft is the **only copy**. The sweep's
404/403 refusal and `.discardServerWins` branches therefore also skip any id a checkpointed
record is waiting to migrate onto (`anyCheckpointedRecord(forServerID:)`, scoped to
`(serverOrigin, signedInUser.userID)`, while device-wide protections read `pendingCreates`
or `anyCheckpointedRecordOnAnyServer(forServerID:)`). Only those
branches, never the push: the push is what clears `finishMigration`'s both-drafts guard.
Without it a `.forbidden` resume — or any pass where the record is not replayable this
session — marks that draft `.failed` or stamps a conflict instead of keeping it untouched.

**But it takes the body back to the local id *first*.** A death inside the migration
can leave the only copy under `serverID` — the draft is written there before the local
one is removed, so that no instant exists with the content nowhere — and the
checkpoint is the last thing tying it to the record. Clear it first and the body is
**orphaned**: the re-POST mints a *different* server id and its body chain looks under
the local id and the new one, never the old, so it builds an empty document, and the
stranded draft is left failing under a dead id when `runSyncPass` GETs it and takes the same 404.

**And it starts over only when nothing is left under that id.** The premise of the whole
branch is "the checkpointed document is gone", and a bare `.notFound` does not establish
that — a proxy hiccup maps to it too ([`standards/editor-save.md`](standards/editor-save.md) invariant 0c). Two effects hang off that
premise: discharging the conflict drops the held keystrokes, and
clearing `syncedServerID` disarms the server-id suppression above — after which
`runSyncPass`, next in the *same* pass and on the *same* 404, marks the draft failed while
a re-POST mints a separate document.

**And a missing draft is not evidence there never was one.** The gate below asks whether
work survives under the server id — but a save that started *and settled successfully*
inside the resume's own fetch window has `finish` remove its draft on the way out, so it
manufactures the very emptiness the gate reads as "nothing to lose", while the 404 that
came back may have been answered from the state before it. Starting over there re-POSTs a
document that exists and holds the body the user just watched save. So the start-over
carries `!mayPredateSave(marker)` as well: concurrency evidence is *insufficient* on its
own, which is why the draft-absence gate exists, but insufficient is not unnecessary — the
two guards close different harms (the draft-absence one, losing the body; the marker one,
duplicating the document). The take-back's identical conjunct cannot stand in for it,
since the take-back is skipped outright whenever a local draft is present.

Gating that on evidence of *concurrent* activity alone is not enough, because the user who
typed under `serverID` and then navigated away leaves no such witness — and theirs is
exactly the work at stake. The sufficient question is not "is anyone busy?" but "is anything
still there to lose?", so the start-over requires `draftStore.draft(for: serverID) == nil`:
take the body back if this is the partial-migration window, and otherwise leave the
checkpoint in place and re-ask next pass. Insufficient is not unnecessary, though — it
carries `!mayPredateSave(marker)` (above) and `!hasOpenEditor(serverID)` beside it, and the
three close different harms: draft-absence, losing the body; the marker, duplicating the
document; the editor, retracting the checkpoint while a screen is still writing under that
id and thereby disarming the sweep's server-id suppression. The take-back carries the concurrency conjuncts for its own reason — it can run with a
live editor on `serverID` (`runCreatePass` only guards the *local* id), and removing that
draft would yank the screen's disk backing and split the conflict mirror
`persistConflictOnDraft` keeps whole.

This does mean a genuinely deleted document can strand: checkpointed forever, two GETs per
trigger, its body on disk but unreachable. That is the same stuck-but-lossless outcome the
`.forbidden` resume already accepts, and it is bounded by the same owed recovery affordance —
recorded below. Discharging unconditionally would drop the conflict hold on a bare 404;
stranding is recoverable whereas dropping the hold is not.

**Order is the whole point.** These are two independent
UserDefaults keys, so a kill between them is a real state: move-then-clear is
self-healing (record still checkpointed, local draft back, so the next resume just
clears), while clear-then-move reproduces exactly the loss the move exists to close.
Guarded on the local draft being absent — the discriminator `finishMigration` uses —
since with one present this is not the partial-migration window and the `serverID`
draft is the user's own separate work, which must not overwrite the local body. (Not
"work against a real document" — that is `finishMigration`'s reasoning, where the
fetch succeeded; here it 404'd, so the document is *probably* gone — a bare
`.notFound` is not proof, which is the whole reason for the guard described above.)
That case is no longer a loss: with both drafts present the start-over declines too,
the checkpoint survives, and the checkpoint is what stops `runSyncPass` marking the
`serverID` draft failed in the same pass. Both bodies stay on disk.

**`.notFound` only, never `.forbidden`** — a bare 403
is not evidence a document is gone (an ancestor access recompute can 403
transiently), and acting on it here creates a duplicate and orphans the original,
which is unrecoverable. `.routeNotFound` is likewise transient here: it is a fact
about the route, not about this document. Note the bad-`Origin` argument does *not*
apply on this call — `performRequest` attaches `Origin`/`Referer` only to non-GETs,
so a CSRF 403 cannot reach a GET; that argument belongs to the create POST, where
`handleCreateFailure` uses it. And the cost here is **not** "merely stuck": a
genuinely revoked document lands in exactly the state the `.notFound` branch calls
unreachable — withheld from `pendingLocalDocuments`, never pushed, two GETs per
trigger — with its body alive only in the local draft. The trade is deliberate (an
unrecoverable duplicate versus recoverable invisibility); making such a record visible and dischargeable is still owed.

**"Checkpointed but not migrated" is a state to design for**, and no longer requires a process death: the checkpoint-to-migration stretch has no suspension point,
so the server-id guards can only *prolong* it, and the editor re-check that would
create it is `EditorView.onAppear` → `noteEditorAppeared`, wired for every document. It is
ordinary now that it is wired, because
those guards bail after the checkpoint, as will the editor re-check. (The *delete*
re-check is the one exception: there the record is gone, so nothing is left to resume and
the server document is simply orphaned.) In it the server holds an empty document, the record is withheld from the
local list,
and the content is still in a draft under the local id. Nothing is lost — the
next pass finishes the job — but a list fetch landing in that window shows the
empty server row, so the UI change owes an answer (suppressing a fetched row
while a matching checkpointed record exists, which needs the checkpoint exposed).
**And the offline case is worse**: `pendingLocalDocuments` withholds the row from the
instant the checkpoint lands, while `insertIntoListCaches` runs only inside the
migration — so a deferred migration plus a launch with no list fetch leaves the document
in *neither* surface. Nothing is lost (the draft is on disk) but the only route back is
going online, and the withholding rationale — "the fetched list is where it belongs" —
assumes a fetched list exists.

## Documents deleted on this device (2026-08-07)

Deleting a document while the server is out of reach used to do one of two things,
both wrong. For a server-backed document — including every sub-page — the `DELETE`
failed and `OptionsViewModel.delete()` set `errorKey`, leaving the Options sheet up
with "Couldn't delete document. Please try again." and no way to make it stick. For a
sub-page created offline under an ordinary *server* parent it "worked", but the row
stayed in the parent's Subpages list and in the Pages drawer, tappable, opening an
editor for an id no record named — the synthetic `Document` that `addSubpage`'s
retryable fallback had pushed into the in-memory `subpages` array, which nothing could
take back out once the record died (`mergedSubpages` short-circuits on an empty local
set and returns the fetched array unfiltered, and offline neither `revalidate`'s body read
nor its concurrent children read succeeds). That second half was a plain bug and is fixed by making
the read-time merge the **single source of local rows**: neither fallback appends any
more, exactly as their local-parent branches already declined to.

The rest is a queue, and it mirrors the create replay closely enough that the pieces
should be read side by side.

### The tombstone

`PendingDocumentDeleteStore` (`dev.llun.Schrift.pendingDeletes`, quarantine key
`….unreadable`) holds `PendingDocumentDelete { documentID, requestedAt, serverOrigin,
ownerUserID }`, keyed by the bare `<document>` id while it is the device's only tombstone for
that id — the key an earlier build reads and removes, so a downgraded build's Undo still clears
it — and by `<server>|<owner>|<document>` (empty owner segment for nil) only while two servers'
or accounts' tombstones share the id. Every read and write re-keys from the records' own stamps
(keeping the newer `requestedAt` of two copies of one tombstone, with no `UserDefaults` writes
on launch), and `save`/`remove` match `(documentID, serverOrigin,
ownerUserID)` so records for other servers or accounts are never dropped. Same conventions
as the create store — all-or-nothing decode,
quarantine before every read-modify-write, a **sticky** `holdsUnreadableData`,
millisecond dates because `requestedAt` carries replay order, every future field
Optional-on-decode. Backup-included and surviving sign-out, because a queued deletion
is work the user asked for that has not happened yet.

**`documentID` is always a server id.** That is the invariant everything rests on, and
it is what keeps tombstones and create records from ever describing the same thing: a
create record names an id the server has *never* seen, a tombstone one it definitely
has. A document that exists only on this device has nothing to DELETE, so deleting it
is complete the moment its record and draft are dropped — it never gets a tombstone,
offline or not. A **checkpointed** create record is the one shape that is both at once,
and even there the tombstone names its `syncedServerID`, which is a real document.

Two deliberate divergences from the create store, both documented at the declaration.
There is no batch remove: that store's one-write rule exists for the sub-page cascade,
and tombstones have no cascade. And corruption here is far milder — unknown tombstones
mean deletions silently stop replaying and rows stop being struck through, recoverable
by deleting again, where unknown *records* would disarm the holds that guard the only
copy of a document. So quarantining the bytes is most of what this store needs.

**One consequence is not mild, though.** With every tombstone unknown, the create pass's
resume guard is disarmed too — so a checkpointed record whose DELETE landed in a pass that
died before its cleanup would read the 404 as "gone", clear its checkpoint, and re-POST the
document under a new id, which no later launch can undo. So the coordinator mirrors the
flag (`deleteStoreUnreadable`) to gate the resume start-over, and also to suppress
`runSyncPass`'s 404/403 failure stamp and `.discardServerWins` conflict stamp while the
tombstones are unknown.

### Queue time

`OptionsViewModel.delete()` splits on the failure the server actually gave us, and
**never on `isOffline`** — that flag is derived from Home's last *list* fetch, so it is
wrong in both directions here. `retryableSaveFailure` (transport, 5xx, rate limit, a refused cross-origin redirect) plus
a known signed-in user queues the tombstone, sets `didQueueDelete` and reports
`didDelete` so the screen pops; anything else keeps the old error. A deletion nobody can
be attributed to reports the error too — an unattributable tombstone would be neither
sent nor shown, so it would vanish while leaving a row that looks alive. That is the
same rule `createLocalDocument`'s required `ownerUserID` enforces at the mint site.

Both server-addressed branches take the split, and the plain one also gains the
`.notFound` carve-out the checkpointed branch always had. Worth knowing: the *common*
checkpointed delete arrives through the **plain** branch, because a checkpointed record
is withheld from `pendingLocalDocuments` and the user meets the document under its
server id, where `isPendingCreate` answers false.

**The queued path clears nothing local.** `EditorView` routes on the flag to
`EditorViewModel.handleDidQueueDelete()`, the sibling of `handleDidDelete`: it bumps the
children generation and latches `isDocumentDiscarded`, but keeps the draft, the create
record and the cached body, because those are what the undo restores.
This is a deliberate exception to "every purge path clears the record" — it is a
*deferral*, discharged by exactly two terminals (the undo, or `completePendingDelete`)
— and it cannot wedge the save pipeline, because nothing can enqueue for a tombstoned
id.

### The suppressions

Five, and each exists for a specific failure.

`enqueue` holds rather than starting a save. The deleting screen pops and every fresh
editor is gated at `load()`, but a **second, already-loaded** editor goes through neither —
push a document from Home and again from Search, delete it in one, and the other's next
keystroke would PATCH it. The draft is still written, so the work is on disk either way.

Both paths that clear a tombstone — `cancelPendingDelete` and the `.forbidden` refusal —
**unwedge** the parked slot, because `runSyncPass` skips any document whose `queued` slot is
non-nil, so a save left parked wedges the document out of the replay permanently.

They clear it **without sending it**. `releaseHeldSave` goes straight to `start` — a full
overwrite with no reconciliation — and every other release in this file runs behind a proof: a
decided `.push`, or the user's own "Keep my version", which also advances the baseline. These
two have none, and a tombstone survives launches, so the parked body can be days old. The
draft is write-ahead, so clearing the slot simply hands the body back to `runSyncPass`. Neither
touches a slot a **conflict** hold owns — that one is the pill's payload, and its own resolvers
drain it.
`releaseHeldSave` in turn refuses for a tombstoned id on exactly the terms it already refuses
for a pending create: it is one of the two paths that reach `start` without passing the hold,
and the editor clears conflicts from five places. It also gained the **conflict** check its
two sibling paths to `start` always had — safe to omit while `clearResolvedConflict`, which
nils the conflict on the line before, was its only caller, and a full-overwrite of the
co-author's body the moment a caller that does not clear it was added.

`runSyncPass` skips a tombstoned draft before the fetch, and restates that in both
the 404/403 catch and the `.discardServerWins` branch, in the file's existing
belt-and-braces style. The draft is the undo's only payload; pushing it would race our
own DELETE, and marking it failed or recording a conflict while the deletion is
cancellable would be wrong.

`runCreatePass` holds a record whose `parentID` is tombstoned. Unlike the local-parent
case, that parent *is* a real server document, so the POST would **succeed** — filing a
brand-new sub-page into something about to be deleted, to be orphaned or taken down
with it.

And it refuses to resume a record whose `syncedServerID` is tombstoned. **This is the
resurrection guard.** Past it, `replayCreate` takes its resume branch, GETs
`formatted-content` on the checkpointed id, reads the expected 404 as "the document is
gone", clears the checkpoint — and the next pass re-POSTs the document from its draft.
The user's deletion would reliably undo itself, and the document would come back under
a new id with its old body: the same resurrection `discardPendingWork`'s server-id
branch documents, reached one error over. No `finishMigration` change is needed.

### The replay

`runDeletePass()` joins the existing `syncPendingDrafts()` funnel and runs **first**, so
a landed DELETE removes its record, draft and cache entries before the create and sync
passes look (both re-read their stores per iteration, so a completion inside a pass is
visible to the rest of it). It shares the funnel for the same reason the create replay
does: two overlapping passes sending the same DELETE would report a 404 to the second.

Its shape mirrors `runCreatePass` — a cheap no-work gate before any round trip, one
`/users/me/` per pass, every tombstone re-read from the mirror after each await. The
account fetch is deliberately **not** shared with the create pass: hoisting it would
reorder that pass's own gates, several of which are pinned by "not even `/users/me/`"
tests, and the both-passes-have-work case costs one extra GET. The session gate runs
*before* the send, because a foreign tombstone sent under this session's cookies would
likely take DRF's 403-as-404, which the ladder below reads as "already deleted". An open
editor defers, on the tombstoned id and on a checkpointed record's local alias.

The outcome ladder is written out rather than delegated to `retryableSaveFailure`, which
lumps `.notFound`, `.forbidden` and `.routeNotFound` together as "not retryable" where
here they are three different answers:

| outcome | what happens |
|---|---|
| 2xx, `.notFound` | complete — the 404 is the expected second half of a completion torn by a crash, as well as a co-author's delete |
| `.forbidden` | **terminal, and gives the document back** — this session may not make the deletion, so retrying forever would strike the row through for good |
| `.routeNotFound`, `.sessionExpired`, transport, 5xx, 429 | keep the tombstone for a later trigger |

`completePendingDelete` runs `discardPendingWork` (which nils `queued` before clearing
the conflict, drops the draft, and cascades a checkpointed record's local subtree), then
the content cache, the children cache (its own entry **and** its ghost in every other
parent's level), then `DocumentCacheStore.removeDocument` — and removes the **tombstone
last**. Every step before it is idempotent and the DELETE answers 404 the second time,
so a crash mid-cleanup resumes and finishes. The reverse order has a window in which the
deletion is forgotten while the draft, record and cache entries survive: the row comes
back, and a checkpointed record's resume re-POSTs what the user deleted. Same argument,
and the same direction, as `migrateCreatedDocument`'s "the record is removed last".

`DocumentCacheStore.removeDocument` **never fabricates**: a list that was never cached
stays nil, because nil and `[]` are read as different everywhere and writing an empty
array would tell Home it had fetched and found nothing.

### What the user sees

When a deletion lands, every list holding the row **drops it** — and *filters* it out of any
fetch already in flight rather than cancelling that fetch. Bumping a load generation is the
obvious way to satisfy invariant 0b here and the wrong one: `HomeViewModel.load()` captures a
generation, kicks `recoverDrafts()`, then awaits the list calls, so a deletion landing in that
window fires from **inside** the load it would be cancelling — discarding the whole fetch
rather than one row, leaving the list stale, `isOffline` unset and the spinner stuck on. The
Pages drawer is the exception that keeps its per-level bump: discarding a stale level fetch is
exactly what it wants there, and its `loading` flag is cleared in a `defer`. It bumps for
**every** loading level rather than only the ones already holding the row — the unprotected
case is the common one, a level being fetched for the first time, where the row is in the
response and nowhere else yet — plus the deleted document's own level, or an in-flight fetch of
*its* children re-creates the entry the purge just dropped. The editor's Subpages list bumps
`childrenGeneration` for the identical reason.

**An unreadable delete store also suppresses the 404/403 failure stamp and `.discardServerWins` conflict stamp.** `pendingDeletes` is empty then, so
`isPendingDelete` answers false for every tombstoned document and a 404 or stale legacy
check on an unknown tombstone would otherwise mark the draft `.failed` or conflicted.

When a deletion lands, every list holding the row **drops it** rather than letting it
un-strike back into looking alive — `observeDocumentDeleted` is a fan-out precisely because
Home, Shared, Search, the Pages drawer and the editor's Subpages each keep their own array, and a single
closure would let one subscriber silently overwrite another.

Every list that can show the document strikes it through and dims it, with a trailing
delete glyph: Home (pinned and recents), Shared, Search, the editor's Subpages section
and the Pages drawer. Tapping offers the undo instead of opening. The predicate the rows
ask is the **scoped** one (`isListablePendingDelete`) — tombstones survive sign-out and
the metadata caches are per server but neither account-scoped nor cleared, so an unscoped answer would
strike one user's document through another's list and offer them a button cancelling a
deletion they never made. `isPendingDelete` (this server, failing closed while identity or
the tombstone's owner is unknown) gates writes and the editor, never rows. The scoped
predicate reads `pendingDeletesVersion` first, so a row calling it from a view body
re-renders the moment a deletion is queued or undone rather than at the next list fetch,
which offline never comes.

The native open gates on the tombstone — and, for the same
reason, the Pages drawer's level fetch, the live-collaboration socket, and "Add a subpage"
(a child filed into a doomed parent is held by the create pass and then re-rooted by the
probe: a document the user never asked for, from a parent they threw away). So a document
reached by an in-document link, a stale `NavigationPath` value or the iPad detail column
opens on the read-only `.pendingDelete` page, says what is waiting, offers its own undo
where `canUndoPendingDeleteForThisDocument` holds, and asks the server nothing. It is not
terminal like `becomeUnavailable`: the next open after an undo proceeds normally, and
reading the expected 404 as terminal would bury an undoable state under a permanent one.

### The undo, and the race it can lose

The window is one request wide — the send is the only suspension point, and both the undo
and the pass's re-read are synchronous on the main actor — but it is reachable, and getting
it wrong cost the user their text.

Leaving the local side untouched is **not** enough. With the tombstone gone, every one of
its suppressions is off, and `runSyncPass` — later in that very pass — finds a draft whose
document now 404s (because the pass itself just deleted it), passes all of its guards,
and marks it failed under a dead id that can never sync. The user pressed "keep this
document", not "strand my draft on a deleted page".

So the undo is *honoured* instead. `reviveAsLocalDocument` re-mints the document as one this
device owns, carrying the body over from the draft (or, failing that, the cached copy), and
the create replay POSTs it. That is exactly what the checkpointed path already got for free
through its `.notFound` start-over; this gives the plain server document the same recovery.
**The revive runs even with an editor open on the dying id**, unlike every other record
remover here. Deferring is the obvious choice and the unsafe one: the tombstone is already
gone, so `runSyncPass` later in the same pass marks the draft failed under a dead id — and
a relaunch never reconsiders the revive, since `openEditors` is empty and so is the
tombstone. A screen still open on the dead id is torn down, and its flushed body was just
carried into the revived document.

**A checkpointed record takes a different branch, and must.** Its body still lives under the
record's `localID` — the migration has not moved it — so a revive keyed on the *server* id
finds nothing, falls through to the purge, and `discardPendingWork`'s checkpointed branch
then cascades the local subtree and takes that body with it. The record is also all this case
needs: clearing the checkpoint hands it back to `runCreatePass`, which POSTs it fresh under a
new id, exactly as the `.notFound` start-over does. Everything local stays put.

Ordering follows `migrateCreatedDocument`: the new draft is written before the old one is
removed, so the body is never nowhere. Two losses are unavoidable from here — the document
comes back as a **root** (a draft records no parent) and under a **new id**, so links to the
old one still point at something gone.

### Accepted residuals

- **`.forbidden` restores the row silently.** There is no notice channel here — the same
  gap a `.failed` create has. The user sees the strikethrough disappear and nothing else.
- **A revived document loses its parent and its id** (above), so a sub-page comes back as a
  root and inbound links break.
- **A screen open on a revived document's dead id goes terminal** when the deletion is
  announced — content cleared, editing blocked, "no longer available" on screen, exactly as a
  404 open leaves it. Ending the session *without* that was worse than doing nothing:
  `isDocumentDiscarded` alone left the body on screen and editable while every save
  returned on the latch, so every keystroke reached neither disk nor server
  nor an error. The body as of the undo is safe in the revived document; edits made on that
  screen between the undo and the announcement are not carried across.
- **A gated editor's banner follows the fail-closed gate; only its undo is scoped.** The
  banner shows wherever `isPendingDelete` holds — this server, any owner while identity is
  unknown, and nil-owner tombstones — so another server's tombstone, or another account's
  while identity is known, never locks this session's editor. Where the gate holds but Undo
  cannot act (identity unknown, nil owner) the banner shows without one, and
  `cancelPendingDelete` only cancels the signed-in account's tombstone on the current
  server (a restore from the trash names its own account, so its tombstone goes even if
  the sign-in changes meanwhile). Device-wide protections (`hasPendingDeleteOnAnyServer`) still protect replicas,
  open-editor sync kicks, and refusal cache clears across servers and accounts.
- **Deleting a server parent still re-roots its local sub-pages.** Unchanged, and already
  recorded as owed above: the cascade only runs for a *local* subtree.
- **An unreadable delete store stops deletions replaying** until it is quarantined and
  the user deletes again. Deliberately milder than the create store's equivalent, which
  suppresses destructive branches instead.

## Offline pin and unpin

Pin changes use the existing `POST`/`DELETE /documents/{id}/favorite/` API and the
version-compatible favorites collection. The internal favorite fields and localization
key remain unchanged; all user-facing error copy says pin.

`DocumentActions.setFavorite` persists the latest desired state before the UI changes.
`PendingDocumentPinStore` uses a composite **server origin + account UUID + document UUID**
key, so repeated toggles overwrite only that account's intent for that document. Each
write gets a unique intent UUID; a delayed response cannot remove a newer toggle. The
record also holds the previous server bit and an optional real metadata row passed
from navigation through the editor into Options (with a cache fallback), so a pin
from Search or a cached subpage can appear in Home without inventing document metadata.
The store is backup-included and survives sign-out. Foreign server/account records remain
dormant; an unknown account cannot create offline pin work. Corrupt pending bytes are
quarantined before a new intent replaces the live blob.

The app-scoped `DocumentPinCoordinator`, owned by `DocumentSaveCoordinator`, projects
these records over raw list snapshots. Home uses the projected Pinned membership to
subtract Recent; an unpin returns a pinned-only row immediately. Options, Shared and
Search read the same account-scoped state. Pending flags never enter the unscoped
metadata caches, so an account change cannot inherit another account's optimistic pin.
A stale or agreeing fetch cannot consume an unsent intent.

Replay runs after deletions inside the existing launch/foreground/reconnect funnel, and
an online toggle can also start the serialized pin replay. Work Offline sends nothing;
leaving Work Offline or completing reauthentication resumes pins. Learning a previously
unknown account at launch or reconnect resumes the queue too. Before mutation,
`/users/me/` must match the remembered owner. Every awaited response rechecks owner,
intent identity and deletion holds. A coalesced trigger survives interrupted account
verification or an owner change inside the replay pass: the next pass re-reads identity
and candidates instead of losing the new account's reconnect. A local create UUID is rejected at the action layer
and held at replay; no favorite endpoint ever addresses it. A pending deletion holds
pin replay and pin affordances; undo releases the old pin intent, while completed
deletion clears it and its settled projection.

| Replay result | Local result |
|---|---|
| 2xx | Settle the sent intent; if superseded, advance the newer intent's rollback baseline and send its desired state |
| Transport, 401, 429, 5xx, decoding | Keep the desired state pending for a later trigger |
| 400/403/404/missing route/other terminal 4xx | Restore the last known server bit, drop this intent, show “Couldn't update pin. Please try again.” |
| Owner changed or deletion started during request | Leave settlement to the matching session or deletion flow; publish nothing into the new session |

Success and terminal rejection write a **scoped settled projection before removing the
pending intent**, then update existing list caches without fabricating never-fetched
lists. The scoped last-known bit survives relaunch, including when partial Home pages
omit the document or cached subpage metadata still carries its old flag. Each surface
captures the coordinator revision when issuing a read: settlement wins over older reads,
while newer reads can reflect a pin changed on the web. After Home caches a newer answer,
the persisted record releases membership protection for those cached pages; it keeps the
known flag for older metadata and the next toggle's rollback baseline. Home identifies
cache reads explicitly, so switching to Work Offline and relaunching preserve the same
partial-page membership without mistaking it for an older screen snapshot. Deletion removes
these scoped records for `(serverOrigin, ownerUserID)` only (including any recorded pin
failure), and a landed move updates `allowsRecentFallback` only for `(serverOrigin,
ownerUserID)` so another server or account's pin intent is untouched. This closes success →
stale cache overwrite → relaunch without
vetoing newer server reads or inventing favorites-page membership.
Fresh Search, Shared and children reads reconcile changed flags for older Options too.
They capture both account and pin revision before the read; old responses and account
changes cannot replace newer scoped observations. All projections observe identity
invalidation even if the account was unknown at their first render.
Fresh pinned-list membership stays independent of metadata flags: the list and the feed are
separate requests, so a favorite missing from the list can remain in Recent, and its absence
cannot prove an unpin.
A landed move records whether synthetic Recent fallback is allowed in the pin record,
so an unpin cannot reinsert a filed row even after relaunch or an in-flight settlement.
Real future feed rows remain authoritative, including servers that list subpages.

Tests cover offline pin/unpin, coalescing, relaunch before and after settlement, stale
and agreeing reads, cross-screen membership, account/server isolation, real replay
through Home, Work Offline, auth/transient/terminal failures, superseded completions,
local-document guards, deletion holds/undo, deletion during replay, unknown identity
recovery, pagination disagreements and moves during unpin. Race tests use explicit
`MockURLProtocol.ResponseGate` delivery ordering.

## A photo queued on this device (2026-08-07, in progress)

> Revised: the insert, render and replay work has since landed (see the end of this
> section), so Photo is offered offline; the status paragraph below is the original
> foundation-only snapshot.

**Status: foundation only.** The placeholder vocabulary, the store, and the save hold
have landed. Nothing yet *mints* a placeholder — the photo-insert path is still gated
offline exactly as described above — so this section describes machinery that is inert
until the replay pass and the insert/render work land. It is written down now because
the hold ships now, and a reader hitting a held save needs to know why.

A photo picked with no network cannot be uploaded, so the block that goes into the
document names the *record* rather than a media URL: `schrift-attachment://<localID>`.
`PendingAttachmentStore` holds the record (UserDefaults) and the prepared JPEG (a file
under Application Support). Both halves are **backup-included** and there is no
eviction — until the upload lands those bytes exist nowhere else, so the
`DocumentContentCacheStore` template this otherwise copies is wrong on exactly those two
lines. Records use the *create* store's quarantine + sticky-`holdsUnreadableData`
discipline, because the first write after a corrupt read would otherwise rebuild the blob
and leave every surviving placeholder record-less.

`parseImageLine` allowlists that one scheme, so a queued photo is a real `.image` block:
`addsImage` verifies an insert by re-parsing and counting image blocks, and an `.unknown`
block would fail that check *and* drop the document out of incremental-save eligibility.

**What keeps it off the server is a content-keyed save hold.**
`markdownReferencesPendingAttachment` is asked of the markdown each save is about to
push, at four gates: the three paths that reach `start` — `enqueue`'s park (a fourth
disjunct, and a third in the `.pendingSync` stamp, that one additionally gated on nothing
being in flight), `releaseHeldSave`, and `finish`'s queued restart — plus a pre-fetch skip
in `runSyncPass`, which reaches `start` only by way of `enqueue`. Keyed on *content*, never on the store, so a store that cannot be decoded
stalls the replay instead of leaking a placeholder; and because each gate parses the save
in front of it, a document holding two queued photos releases only when the last one
lands, with no per-record bookkeeping.

Three properties are easy to get wrong and are each worth a regression test:

- **`runSyncPass`'s skip prevents premature conflict stamping, not just a wasted fetch.** The `.push` branch
  would be held by `enqueue` anyway, while `.conflict` or `.discardServerWins` would
  record a conflict before attachment replay uploads and rewrites the placeholder.
- **The predicate and the rewriter must agree on identity.** `pendingAttachmentID`
  tolerates either case and a trailing slash, and `parseImageLine` classifies on a
  lowercased scheme — so both are matched pairs of the same question. Too strict in the
  predicate **leaks** (an uppercase scheme is a real image block that the hold would
  miss); too strict in the rewriter **wedges** (held forever, never rewritable). The
  rewriter also splits lines exactly as `parseEditorBlocks` does, CRLF and lone CR alike;
  note CRLF is a single Swift `Character`, so matching `"\r"` and `"\n"` separately
  silently misses every CRLF document.
- **A held save must not read as a saved save.** The `.pendingSync` stamp is what makes
  the editor's status honest. This is the first hold that can co-occur with a save
  genuinely in flight, which is why that disjunct alone is gated on `inFlight == nil`.

**The replay** (`runAttachmentPass`) runs inside `syncPendingDrafts`'s coalesced loop,
between the create replay and the draft replay — after the creates, because a photo in a
locally-created document cannot be uploaded until that document has a server id; before
the drafts, because the upload is what releases the hold. It has no triggers of its own,
so two overlapping reconnects cannot upload the same record twice.

It is **two-phase**, exactly as the create replay is and for the same reason: the resolved
media URL is checkpointed onto the record *before* any markdown is rewritten, so a death
between the two resumes at the rewrite rather than uploading a second copy. The attachment
endpoint has no idempotency key; nothing else closes that window.

Everything after the upload happens in **one synchronous main-actor turn with no awaits** —
draft, queued slot, open editor, record removal, re-enqueue. That is the safety argument
rather than a style preference: an editor open on the document can flush at any suspension
point with in-memory blocks that still name the placeholder, so a rewrite split across an
await could remove the record and then have that flush reintroduce a placeholder nothing can
resolve. Within one turn the interleaving is unrepresentable.

The hand-back is a **re-`enqueue`, not a release**. Nothing can rewrite a parked
`PendingSave` in place, and `enqueue` re-derives every hold from the content it is handed —
so a second queued photo, a conflict, or a pending create still parks it correctly, and a
draft left by a *previous process* (where the in-memory queued slot is empty, so there is
nothing to release) is pushed rather than waiting for a keystroke. The rewritten queued slot
is rebuilt from the markdown.

Per-record gate order, and each position is load-bearing:

1. **Re-read from the mirror** — every await is a window in which the user can delete the
   document or discard the photo, and acting on a stale copy would resurrect it.
2. **Session scope** (`serverOrigin` + `ownerUserID`, failing closed on an unknown owner).
   A record failing this is kept, silent, and *never collected*: dormant means no requests
   **and** no deletion, or signing in elsewhere would delete the only copy of someone's photo.
3. **Collection**, before the failure skip — otherwise a terminally-failed record whose
   document was deleted is never cleaned up. Deferred while an editor is open, since that
   screen may be about to flush a body that still names the photo.
4. **Terminal failure skip** — a server rejection on the merits is the user's to answer, via
   the image leaf's Retry/Remove.
5. **Parent-create gate** — a photo in a document the server has never seen would POST to
   `documents/{local-uuid}/attachment-upload/` and 404.

`migrateCreatedDocument` re-keys attachment records onto the server id **before**
`removePendingCreate`, beside the children re-key and for the same reason: the create
record's presence is what makes the pass skip them, so while it exists every record naming
the document is held whether or not it has been re-keyed, and a kill mid-loop simply redoes
an idempotent rewrite. The reverse order would both POST a dead local id *and* let collection
read the removed local draft as "unreferenced" and delete the photo. The placeholder names
the *attachment's* id, so no markdown needs rewriting there — the hold follows the content.

**Photo insertion** is no longer gated on connectivity. The native editor's slash
menu and media inspector insert the block and queue its bytes at once, online or
offline (`NativeMediaUploads` → `DocumentSaveCoordinator.queueNativeAttachment`);
the coordinator uploads when it can. A local document (no server id) is refused
with a notice, since there is no document to upload against.

**File insertion is still gated, and the asymmetry is the point.** `filteredSlashItems` keeps
its parameters and filters on `SlashMenuAction.requiresImmediateUpload`, which is now true for
`.insertAttachment` alone. A photo has somewhere to go when the network doesn't; a file does not
yet. Giving File the same treatment means a placeholder shape the parser classifies, a hold that
recognises it, and a replay branch that uploads it — the three pieces this photo work is made
of. Until they exist, the narrower predicate is what keeps "offered offline" from meaning
"opens the picker, reads the file, and fails".

**The block exists before its upload**, as the web does it: the slash menu inserts
an empty media block, and the upload records the block's slot (kind and url) when it
starts. A block deleted, retyped or filled before the commit refuses it and drops the
record, so a queued photo never lands in a block that no longer wants it.

**Rendering** branches ahead of `MarkdownImageView` on the read-only waiting-classic
page (`NativeDocumentShellView`), because a placeholder can never match an http(s)
server origin and `imageLoadPolicy` would otherwise fail closed to a tap-to-load card whose host
is a UUID. `PendingAttachmentImageView` renders the bytes from disk and never issues a request.
Its `.missing` state is an affordance as much as a state: a placeholder whose record or bytes are
gone — hand-authored, corrupted, or another account's — still holds the document's saves, and
removing the block is the only way to clear that hold. The display is **owner-scoped**, so user B
sees "missing" rather than user A's photo.

**Owed by the work that follows**, and deliberately not done here:

- `syncCaption` degrades to a passive caption only on `hasConflict`; an attachment hold
  currently still offers a "tap to retry" that `saveNow` no-ops (`pendingSave != nil`).
  It needs the same third precedence input the conflict hold has.
- A placeholder with **no matching record** (hand-authored, or from a co-author) holds
  that document's saves with the image leaf's deletion as the only escape.

## Data flow

```
open document
      │
      ▼
NativeEditorOpen.open() ── one route, kept for the life of the screen
      │  owned replica?       ──▶ .native (restored offline-first; fetched state integrated)
      │  classic work?        ──▶ .waitingClassicEdits (read-only; the replay drains it)
      │  cached body, offline ──▶ .readOnly(.offlineCached)
      │  pending delete?      ──▶ .readOnly(.pendingDelete)
      │  fetch/seed failed?   ──▶ .unavailable(...) with Retry
      │  nothing, offline     ──▶ .unavailable(.offlineNeverOpened)
      ▼
native reader refresh (online, foreground) ──▶ formatted-content ──▶ cacheServerCopy
      │                                        └─▶ applyNativeServerContent (baseline/title)
      ▼
save success (coordinator) ──▶ write cache (markdown+title, syncedAt = now)
delete / 404 / 403 ──▶ remove cache entry        sign-out ──▶ removeAll()
```

**Watch sync.** The iPhone also hands the paired watch a snapshot of the pinned documents and the 20 most recent — title, server update time, whether the account can edit, and the Markdown already in `DocumentContentCacheStore` — as a WatchConnectivity file transfer (`WatchSyncService`). It is sent when Home's lists change, when a document's body lands in the content cache (`DocumentSaveCoordinator.contentCacheWrites`: a save that landed, or a page an editor just opened and cached; coalesced for 3 seconds while the app is active and sent at once in the background, `followContentCacheWrites`), after an applied watch tick's save settles, and when the app goes to the background — there after awaiting `NativeSessionRegistry.drainAll()` and the saves it put on the wire (`awaitSavesOnTheWire`, at most 20 seconds) inside a `UIApplication` background assertion, so what was typed a moment before locking reaches the watch instead of the text before it, except offline, where `followContentCacheWrites` sends it once the retry lands (`sendWatchSnapshotWhenDrained`, which asks the account guards again after that await because a sign-out can land during it). It is sent only when the content changed, and only while the recents list on screen was fetched for the signed-in account (and again once the account is known at launch or after a re-login); a snapshot asked for before the session activates is sent once it can be, and a failed transfer is retried up to three times, counted afresh for new content. Sign-out and a re-login send a cleared snapshot (sign-out asks again once the account id is gone, in case anything was sent in between), and so does a launch with nobody signed in. Snapshot files no queued transfer needs are deleted when the session activates. The watch (`WatchSnapshotStore`) saves what it keeps before the transfer callback returns: a clear always wins, any other snapshot only when it is later than the one held (a held clear included), so a late transfer cannot bring a signed-out account back. The snapshot carries no session cookie or token, and the watch never fetches from the server. The reader shows a table as one card per row, the first cell as its title and each other filled cell with its column's name (`watchReaderLines`). Docs' Markdown leaves math blocks out, so the iPhone adds each one's source to the text it sends as a code block, which the reader draws in a box, from the account's own replica of the page and only while that replica and the cached body hold the same text and every other line keeps its words and place, which ticks rely on (`DocumentSaveCoordinator.watchMarkdown`, `WatchMathPage`); diagrams and inline formulas stay out.

**Watch ticks.** In a document the snapshot says can be ticked (`canTick`: the account may edit it **and** the iPhone already holds a local replica of it), a checklist line on the watch is a button across the row's full width (so the box, the words and the space beside them all take the tap): a tap flips the shown state at once, ticks a selection haptic for that person's own tap — never for a value a newer snapshot changed — and queues a `WatchTick` (the item's ordinal among the document's checklist items, its plain text, how many items the watch saw, and the wanted state) in `watch-pending-ticks.json` beside the snapshot, then sends it with `transferUserInfo` — the system holds it until the iPhone is reachable. A pending line shows a small schedule glyph and says "pending" to VoiceOver; the pending list is recomputed with `watchPendingTicks` whenever a snapshot is kept, so a tick clears when the snapshot already shows its state, its item is gone, the document can no longer be ticked, or it is older than 24 hours (the iPhone drops those too). A done item is struck through; a line the snapshot says cannot be ticked draws its box in the quieter palette ink (with checked and unchecked still distinguishable), is not a button, has no tap target or haptic, and ends its VoiceOver label with "Read-only". The iPhone persists each received tick (`PendingWatchTickStore`, one JSON file in Application Support, excluded from backups, with the server it arrived for) before the callback returns and drains it (`WatchTickApplier`): a tick for another account or another server, or one older than 24 hours, is dropped. A tick never creates a replica — it only ever writes a document this account already has one of, so it cannot skip the editor's typing gates or race the editor's own first seed. The replica is leased headlessly, the item is resolved by ordinal while its text still matches (and the text is unique, or the item count is unchanged), else by unique text, and one `checked` prop is written through the same journal and save path as an editor's edit — so concurrent edits merge and the write is gated by `abilities.update`, never by the watch's `canTick`. A tick whose item is gone, ambiguous, already matching, or refused by a known reader is dropped; a transient failure (a busy lease, ownership that needs repair, no answer about the document) keeps it for the next drain, which runs on container appear, on arrival, on reconnect and after a re-login. After an applied tick's save settles, the iPhone sends a fresh snapshot so the watch's pending mark clears without waiting for another list change. Sign-out clears the store with the rest of the account's data; a tick the system delivers after that is kept without a server and drained by the next sign-in, which drops it unless it is the same account.

## Error handling

- A cached body shown read-only → a failed refresh is swallowed (no error
  banner); the stale copy stays readable. This is the offline-read path.
- `.notFound`/`.forbidden` on open or refresh → terminal "This document is no longer
  available." state with the cache entry purged (§2).
- No local content and unavailable connectivity/Work Offline (or a transport
  failure) → "Go online to open this page" plus "This page hasn't been opened on
  this device yet, so there's nothing to show offline." This is an explanatory
  state, not a generic load error, and it never presents an empty document or an
  editing surface. A transport failure on a still-reachable path offers Retry,
  since no reconnect edge need occur.
- **A satisfied path that black-holes requests (plane Wi-Fi without a purchase) is
  invisible to `NWPath`.** A captive portal is *not* covered: HTTPS through an intercepting
  portal fails with TLS errors, which `isConnectivityFailure` deliberately excludes.
  `DocsAPIClient` reports `TransportOutcome`s, with the instant the request started, to
  `ConnectivityMonitor.report`: a connectivity-class `URLError` (timeout, cannot connect)
  sets `serverUnreachable`; any HTTP response (even a 500) or any path callback — including
  one where the satisfied status is unchanged, such as Wi-Fi to cellular — clears it.
  A request issued on a dead link reports only when its timeout fires, so an `.unreachable`
  whose request started before the last clearing event is stale and ignored.
  `OnlineAvailability.showsOfflineStatus` adds the evidence to `isOffline` for **status
  display only** — the offline banner and the sync caption's wording. The **banners** (editor, Home, Shared) additionally debounce the
  transport evidence (`OnlineAvailability.transportOfflineEvidence`, plus Home/Shared's
  `loadFailedOffline`) through `DebouncedStatus` — show after ~1.5 s of continuous evidence, hide
  after ~1 s of recovery — and OR the Work Offline preference in *outside* the debounce, so
  switching it off hides the banner at once. Display only: controls, saves and `permitsResponse`
  never read the debounced value. `saveStatusDisplay`
  reads `connectionAppearsDown` (path or evidence, excluding Work Offline, which still
  PATCHes saves) and shows a `.saving` state as "Saved on this device" instead of "Saving…"
  for the whole request timeout. Controls and response tokens keep `isOffline` (a control
  disabled on failure evidence would send nothing and never recover), and the
  pending-sync caption's **retry stays a control** (`syncCaption`'s `controlsOffline`):
  transport evidence alone never hides it. Draft sync fires on `appearsOffline`'s true→false
  edge (a path false→true clears it, so one edge covers both); live sockets reconnect on the
  real path edge only. Accepted: on a link where some requests keep timing out while others
  succeed, each unreachable→reached flip re-triggers a coalesced draft sync pass; the rate is
  bounded by real network outcomes. Also accepted: a `.timedOut` from a slow-but-reachable
  server shows offline status until the next response, and after a same-value path callback a
  dead request's timeout is stale, so "Saving…" can show for one more timeout.
- The native open restores drafts/cache before withholding unavailable
  reads. Reconnect revalidates the same model without reinstalling a disk copy
  over editing or clearing unrelated action/save errors. Physical disconnect or
  Work Offline immediately ends an uncached spinner. The open's tail is guarded
  so an old response cannot stop a newer reconnect spinner.
- Search is server-backed online and device-backed offline. The pushed Search field and
  the regular-width sidebar's inline field both keep working offline against this
  device's documents and say the results are from this device only; retained server
  results and recent terms are never used as an offline index. Their view models
  suppress the request at that boundary (`searchOnDevice`), as Quick Access and
  Version history suppress theirs.
- Shared `OnlineAvailability.Token` captures network-path and Work Offline
  revisions. Response guards combine that token with request generations, so
  stale results/content/errors cannot land across offline → reconnect, including
  when the request implementation ignores cancellation. Share/history sheets
  already presented are dismissed when offline; Options remains open and reactive.
- Non-transport failures without a local copy keep their friendly load errors;
  `.sessionExpired` also presents reauthentication, and `.forbidden`/`.notFound`
  preserve terminal cache-purge behavior. Conflict and save errors are unchanged.
- Cache read/write failures are non-fatal (`try?`), degrading to today's
  network-only behavior.

## Testing

XCTest, mirroring the source tree. New/updated:

- `OfflineDownloaderTests` — the whole download over a stubbed server: listing, update, pauses,
  the rate limit, mobile data, unsent work and pages with a replica.
- `DocumentContentCacheStoreTests` — save/load round-trip, `remove`, `removeAll`,
  eviction applied on save, corrupt/missing file returns nil; injected temp
  directory. Plus **pure, filesystem-free** `contentCacheEvictions` tests: keeps
  newest N by `syncedAt`, returns oldest beyond the limit, empty result at/under
  the limit.
- `EditorViewModel*Tests` (split by concern over a shared `EditorViewModelTestCase`):
  - `EditorViewModelSubpagesTests` — `handleDidDelete()` purges the cache entry and
    drafts; `handleDidQueueDelete()` ends the session without purging; a landed
    deletion of this document ends the session;
  - `EditorViewModelChildrenTests` — children fetches write through to the cache, a
    failed fetch leaves `subpages` nil, and a delete purges the children cache and
    strips the document from its parents' cached lists;
  - `EditorViewModelLinkTests` — `openLinkedDocument(_:)` reuses a listed subpage
    without a request, fetches otherwise, and a failed link leaves the open document
    available;
  - `EditorViewModelLocalDocumentTests` — local subpages never enter the shared
    children cache and survive a successful fetch.
- `NativeEditorLifecycleTests` — the native open route: offline never opened shows
  "Go online" and retries on reconnect; offline with a cached body is read-only
  `.offlineCached`; a pending deletion is read-only without fetching; a slow fetch
  stays loading then opens native; a fetch failure is retryable; a local draft
  arriving before a failed fetch routes to waiting classic; a cache-refresh failure
  still installs the native session.
- `NativeEditorWaitingClassicTests` — an offline classic draft routes to waiting
  classic without a request; reconnect drains it and transitions to native; conflict
  keep-server/keep-mine, retry and discard.
- `NativeEditorActivationTests` — first open shows native without waiting for the
  offline cache refresh; a stored Docs 6 config asks for the document without waiting
  for `/config/`, while one with nothing stored still waits for it; a first open builds
  one native surface; a late refresh does not advance the baseline or clobber a
  pending title; a deferred refresh skips the cache write while a save is in flight.
- `DocumentSaveCoordinatorConflictTests` / `…ReplayTests` / `…NativeRetryTests` —
  the conflict hold, draft replay and native retry/backoff.
- `EditorViewTests` — the sync-caption precedence (offline, pending sync, conflict,
  failed save).
- `EditorUnavailableDetailTests` — the unavailable screen quotes the server's own
  response and never inherits a previous detail.
- `DocumentSaveCoordinatorTests` — content cache updated on save success
  (including when no prior entry exists); not updated on save failure.
- Sign-out clears the content cache (`RootView` calls
  `DocumentContentCacheStore().removeAll()`); no dedicated test.
- Pure `syncStatusCaption(lastSyncedAt:now:)` unit test (rule-2 copy only; the
  precedence selection is exercised via the view-model state tests above).

## Rollout / risk

- Additive: a new store plus reordered load logic. The network fetch, save
  encoder, CSRF, and auth paths are untouched.
- Worst case if the cache misbehaves: it returns nil and the editor falls back to
  today's network-only load. No data loss risk — the cache is a read-through
  copy; the server and `PendingDraftStore` remain the sources of truth for
  unsaved work.

## Docs to update alongside implementation

- [`standards/editor-save.md`](standards/editor-save.md) — note the content cache tier and the load precedence in the Editor
  section; add `DocumentContentCacheStore` to the persistence-stores list in
  [`standards/persistence.md`](standards/persistence.md) (with
  the file-based/backup-excluded/sign-out-cleared posture) and the
  [repo-layout map](repository-layout.md).
- [`architecture.md`](architecture.md) — the error-handling line "no offline
  queue/cache in v1" is superseded: previously-opened documents are now cached on
  disk and readable offline with background revalidation (see this doc). The
  "Offline editing/sync queue" non-goal is **also superseded as of 2026-08-01**:
  offline *editing* of a previously-opened document is supported (queued draft,
  replayed on reconnect). Offline *creation* was out of scope then and landed
  2026-08-02 — see "Documents created on this device".
- `README.md` reviewed — it makes no offline/loading claims, so no change.
- This document is a living design doc — kept current as behavior changes.

### 10. Reading positions: `ReadingPositionStore` (2026-11-01)

Not content and not unsynced work: a small per-document record of the block that was at
the top of the screen when the document was left, so reopening — online or offline,
from the content cache or the network — scrolls back to where the reader was.

`ReadingPositionStore` (`dev.llun.Schrift.readingPositions`, one JSON dictionary in
UserDefaults) is keyed by the signed-in account, server origin and document id and capped
at 200 entries, least recently read first. With no known account nothing is read or saved,
and an open document whose account changed under it (a re-login as someone else) neither
restores nor saves, so one account never resumes where another left off. An entry is a block id, a hash of the block's normalised text and its
index; block ids are re-minted by every parse, so after a relaunch the hash (not the id)
finds the block, and a document edited elsewhere still resolves as long as that passage
survives. Anything that cannot be matched, or lies in the first two blocks, restores nothing.

It is **cleared on sign-out** (RootView's `onSignOut`, with the content caches) and is not
touched by the revalidation, delete or cache-eviction paths: a position for a document that
is gone is inert and ages out of the cap. Nothing is written until the reopened document's
restore has been decided (`ReadingPositionSession`), so an early background or navigation
cannot replace the saved position with the top of the page.
