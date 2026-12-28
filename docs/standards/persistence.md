# Persistence (`*Store` types)

- **Startup store reconstruction must settle without preferences writes.** SwiftUI
  may evaluate `@State` initializers again while constructing a view, even when it
  retains the original object. Writing an unchanged UserDefaults value or removing
  an absent key can invalidate `@AppStorage`, rebuild the view, and repeat until
  the scene-create watchdog kills launch. Guard one-time migrations on missing or
  invalid data; preserve existing valid values without writing them.
  `LaunchPreferencesTests` covers the session namespace, legacy list cleanup, and
  a bounded SwiftUI/AppStorage reproduction of the render loop.
- **The server's Docs capability is a per-origin tri-state, and a failed fetch is never
  "legacy".** `ServerCapabilityStore` (`dev.llun.Schrift.serverCapabilities`) records
  `docs6` / `legacy` per `siteOrigin`; **no entry means unknown**, and unknown never
  blocks. Schrift supports only Docs 6+ servers, so sign-in and launch refuse a confirmed
  legacy one ("This server needs Docs 6 or later") — but only a *definitive* answer may
  move the gate: `serverCapability(from:)` accepts only a decoded config that proves a
  route (`ContentSaveRoute(config:)`'s rule: release ≥ 6 or a yhub URL is `docs6`, a
  parsable older release is `legacy`). A 404 (a proxy mid-rollout answers one too), a
  transport failure, a 5xx, an undecodable body, an expired session, or a config naming
  neither proves nothing; treating one as legacy would lock a Docs 6 user out of their own
  server. A sign-in whose fetch proves nothing clears a cached legacy for that origin. It is
  written wherever a config is learned (`DocumentSaveCoordinator.noteServerConfig`, the
  client's `onServerConfig` hook, `ConnectViewModel`, and `ServerSupportGate`'s launch
  refresh). It is `@unchecked Sendable` like `ServerConfigStore` because the hook writes it
  off the main actor, and its reads never write (the reconstruction rule above).
- UserDefaults-backed stores key off `private static let` reverse-DNS constants
  (`dev.llun.Schrift.*`), take `userDefaults: UserDefaults = .standard` as the
  first init parameter, and use `try?` returning a safe empty default — they
  never throw to callers. Extract dedup/recency/limit logic into a top-level free
  function so it is testable without UserDefaults. Stores whose entries carry
  recency semantics (drafts' `updatedAt`, caches' `syncedAt`) encode dates with
  `.millisecondsSince1970`, never `.iso8601` — ISO-8601 truncates to whole
  seconds, making draft-vs-save races and eviction tie-breaks arbitrary
  (`DocumentCacheStore`, which carries no recency data, is the one `.iso8601`
  store).
- **A one-blob store that is read often memoizes its decode on the blob's bytes
  (`DecodedBlobMemo`), never on its own state.** `PendingDraftStore`,
  `DocumentChildrenCacheStore`, and `DocumentCacheStore` (one static memo per list key)
  share static memos across instances: every read still fetches
  the current `Data` and reuses the decoded value only when the bytes are identical,
  so several instances over `.standard`, raw test writes and `removePersistentDomain`
  can never be served a stale copy, and an undecodable blob stays memoized as
  undecodable (`holdsUnreadableData` unchanged). Writes do **not** seed the memo with
  the dictionary they encoded: the `.millisecondsSince1970` round trip is not
  bit-exact, so readers must only ever see what the decoder produced. Same keys, same
  format — no migration.
- **List-metadata caches** (`DocumentCacheStore`: pinned + recent (the
  unfiltered Home feed) + shared lists; `DocumentChildrenCacheStore`: sub-page
  lists keyed by parent document) make every document list instant and
  offline-readable. Both are bound to one server at construction (`serverOrigin`,
  production passes `client.serverOrigin`; bound to none they read and write nothing):
  each Home/Shared list is **one Codable value** under its key
  (`dev.llun.Schrift.cached<Pinned|Recent|SharedWithMe>List`) holding the server it
  was fetched from, its account stamp, the shared total and the rows, and every save
  and edit rewrites it whole, so no crash or older build can leave one server's rows
  under another's stamp (earlier builds' separate `cached…Documents`, `.server`,
  `.fetchedFor` and `.totalCount` values are removed when a store is built, never
  read). The sub-page lists keep one blob per server
  (`dev.llun.Schrift.cachedDocumentChildren|<siteOrigin>`, capped per server); a
  store's first write removes every other server's blob, so only the server in use
  keeps lists, as with Home's; a store bound to a server drops the earlier shared blob
  when built, and one bound to none removes nothing. Another server's list, or one
  with no server recorded, reads as never cached and is replaced by this server's next
  fetch. `DocumentCacheStore` leaves it alone on every edit and purge;
  `DocumentChildrenCacheStore`'s first write to its own blob (a fetch, or an edit or
  purge that changes a list) drops every other server's blob. Both are re-downloadable,
  and nothing unsent is kept in them. They follow
  the content cache's pattern: the VM seeds **synchronously** (init or the
  pre-await phase of `load()`), a loading placeholder may show only when there
  is **no local entry** — list loads return Optional (`loadPinnedDocuments()`
  is the `[]` exception), and nil (never cached) is distinct from a cached
  empty list — revalidation is silent and latest-wins (generation counter),
  transient failures keep cached rows with no error — loudness is keyed to
  **cache existence for the exact list being loaded** (pull-to-refresh is the
  always-loud path — except `.sessionExpired`, which stays silent because the
  client's `onSessionExpired` hook already raised the re-login sheet) — and
  successful fetches write through. Recent and shared-with-me page (`PageCursor`), and their entry is the
  **whole list loaded so far**, every page concatenated, so offline shows all of it; the shared entry also
  stores the server's total (`loadSharedWithMeTotalCount`, written and cleared with the list, decremented by
  `removeDocument`) for Shared's header. An automatic revalidation fetches again every page the list had
  loaded, in order, and the list becomes those pages as the server has them now (`fetchFollowingPages`;
  no fresh first page is merged into older rows): the pages loaded this session, or, after a cold start,
  the whole pages the cached rows fill (`count / 20`, at least 1 — a part page is the next scroll's). It
  stops at a page with no next page, and is all or nothing: cancelled (a tab switch cancels the passive
  re-check's task), a later page failed, or a pull-to-refresh or account change part-way, it leaves the
  rows, cursor, cache and freshness as they were rather than shrink the list. It claims the cursor as it
  starts (`PageCursor.beginRefetch`), so a next page already in flight is dropped rather than joining
  rows about to be replaced. Shared enriches the first page and rows with no enrichment yet, not every
  re-fetched row. A total from a request issued before a deletion here landed has that deletion taken
  off again (`SharedViewModel.serverTotal`); when the server had already applied it (the deletion was
  found by a 404, say), the total reads one low until the next load. A later page that keeps failing
  makes every passive re-check keep the old list, with no error shown (Home's Pinned shelf as well);
  pull-to-refresh, which fetches page 1 only, recovers it. Pull-to-refresh,
  a new query or rows that are not this sign-in's start again from page 1. Rows belong to a sign-in by
  `SignedInSession.ownsList` (the same known account, or, for rows loaded while it was unknown, the same
  identity epoch); a cache without an account stamp re-seeds as nobody's (epoch -1) unless it is the
  rows already on screen. Every page is cached under the rows' account.
  Delete/404/403 purge the **children**
  store only (the document's own entry *and* its ghost in other parents'
  cached lists); the Home/Shared list caches have no purge path — a deleted
  document drops out of them on the next successful fetch. The children store
  caps entries by reusing the pure `contentCacheEvictions` selection. The
  `schrift.workOffline` read goes through the VM's injected `userDefaults`,
  never the singleton. Metadata caches are **not** cleared on sign-out — a
  recorded decision; neither are unsaved drafts in `PendingDraftStore` (full
  document text, deliberately backup-included so unsaved work survives; each is
  stamped with its account's **`ownerUserID`** and its server's **`serverOrigin`** and
  keyed `<owner>|<document>|<server>`, and only that account on that server is shown or
  replays it — nobody while the account is unknown — while the backup, purge and
  photo-collection protections read every account's on every server through
  `allDraftsOfEveryAccount()`. Nothing writes a draft while the
  account is unknown (pages are read-only then, and the coordinator writes no
  owner-less draft), so a bare `<document>` key or an `unknown-<epoch>|<document>`
  slot is only an earlier build's unplaceable draft, read and never replaced (`save`
  leaves an occupied bare key alone): set aside, shown to nobody, replayed by nobody,
  never deleted) nor the
  on-device create records in `PendingDocumentCreateStore` (same reasoning — for
  a document that exists nowhere else, that record and its draft are the only
  copies; surviving sign-out is made safe by the record's **`ownerUserID`**, not by
  `serverOrigin` alone, which identifies the server and not the account) nor the
  tombstones in `PendingDocumentDeleteStore` (a queued deletion is work the user asked
  for that has not happened yet, keyed by the bare `<document>` id an earlier build can
  still remove unless another tombstone shares it, then `<server>|<owner>|<document>` —
  empty owner segment for nil — re-keyed on every read and write keeping the newer
  `requestedAt` without writing on launch, and scoped by `serverOrigin` and `ownerUserID`) nor the
  queued photos in `PendingAttachmentStore` (records *and* JPEG bytes, backup-included
  and owner-scoped for exactly the same reason — an un-uploaded photo exists nowhere
  else); the full bodies in `DocumentContentCacheStore` are, and so is the account
  profile in `CurrentUserCacheStore` (next bullet — cleared, like the account id
  beside it, in `SessionStore` itself and not only in RootView, because it has to go
  on sign-*in* too, which only `SessionStore` sees). **The content cache is the
  one with the RootView-only rule**: `DocumentContentCacheStore().removeAll()` (which
  removes every account's folder) lives in RootView's `onSignOut` closure and **not** inside `SessionStore.signOut()`, so a new
  sign-out path must call it explicitly. `AttachmentCacheStore().removeAll()` runs there
  and also from `SessionStore`'s injected `clearAttachmentCache` (sign-in, cookie
  handover, sign-out); a download that started before a clear is never written back. Displayed image bytes are also cleared at cookie handover, sign-in
  and sign-out through SessionStore's injected `clearImageCache` callback, and the
  login web view's disk and memory cache through `clearWebCache` (also on a relaunch
  after an unconfirmed handover, and `SchriftApp.init` clears it at every launch;
  cookies stay, for the IdP's single sign-on). Its other site data (local storage,
  IndexedDB, …) goes through `clearWebSiteData` on a sign-in that is not provably the
  same account with no other web login since the last confirmed one (a persisted
  confirmed account and web-login count decide it). An intentional sign-out and a stale
  login landing after it remove everything the web view keeps and every cookie in
  `HTTPCookieStorage.shared` (the login copies the IdP's there), ending the IdP's single
  sign-on; a launch with no sign-in marker clears both stores as well. Keep that stronger account-isolation lifecycle. See [`docs/offline-and-sync.md`](../offline-and-sync.md).
- **The account's displayed profile is cached too** (`CurrentUserCacheStore`,
  `dev.llun.Schrift.currentUser`), because `/users/me/` is the only source of the
  email and names and it is a network call: `ProfileViewModel` held it in memory
  only, so offline the user row rendered its "—" placeholder and the account detail
  was unreachable on a screen whose every other row works offline. It seeds the view
  model **synchronously in `init`** (the screen renders `user` in its `body` before
  `.task` runs, so a fetch is a frame too late to be the only source), and `load()`
  replaces `user` from a successful fetch — assigning the failed fetch's nil is the
  bug itself, one frame later. **A fetch that answers nothing re-reads the store; it
  never keeps what is on screen.** Two reasons, and both bite: this view model is
  `@State` in `MainTabView`, which is *not* rebuilt across a re-login (the sheet is
  presented over it while `isAuthenticated` stays true), so the in-memory copy can
  belong to the account that just went away — keeping it would show one user's email
  inside another's session, and the store is the session-scoped answer because
  `signIn` clears it. And at launch `MainTabView.init` runs *before* RootView's task
  fills the cache, so a one-shot seed would leave Profile empty for the whole session
  if the network died in between. A response carrying **no** account detail at all
  (`{}` decodes to an all-nil `CurrentUser` — every field is `decodeIfPresent`) counts
  as answering nothing, or it would sail past `if let` and destroy a good profile;
  an id with no name still counts as an answer. **Two** of the app's `/users/me/`
  callers write through — `ProfileViewModel.load` and
  `HomeViewModel.refreshSignedInUser` (without the second, a user who never opens
  Profile while online still has nothing cached). The others deliberately do not:
  the save coordinator's three replay gates and RootView's awareness provider read
  only the id or the display name, and none of them is a Profile refresh.
  Unlike the stores above it is **cleared at sign-in *and* sign-out**
  (`SessionStore`, plus RootView's belt-and-braces call): it is re-fetchable server
  data with no unsynced-work argument, and it is *displayed* before any fetch, so a
  kept entry would name the previous account on the new user's screen — indefinitely
  if they are offline. It is deliberately **not** merged into `SignedInUserStore`:
  that one answers *whose session is this*, gating what may be listed and sent for
  another account's unsynced documents, so it stays written only from a live fetch —
  `ProfileViewModel` seeds its display from the cache but never lets a cached id
  reach `remember`. Clearing the store is only half of session-scoping the row: the
  view model is `@State` in `MainTabView`, which the re-login sheet is presented
  *over*, so `SessionStore.signInGeneration` (bumped by `signIn`, never by an expiry
  or a cancel) keys `ProfileScreen`'s `.task` and makes an answered sheet re-run
  `load()` — otherwise the previous account's row survives until the user happens to
  switch tabs. Two consequences of that restart: the re-seed is `load()`'s **first**
  line, so a session change blanks the row immediately instead of after a round trip
  (or a ~60s timeout), and both awaits are followed by a **`Task.isCancelled` guard**,
  since the restart cancels the load in flight and a cancelled load holding an
  already-resolved response would otherwise write the previous account back into both
  stores — re-arming `SignedInUserStore`, the one that gates replay. The one predicate that decides whether that row is *tappable* is
  `accountDisplayName`, the same one `AccountScreen` branches on.
- **Both identity stores are forgotten when the *cookies* change hands, not when the
  sign-in succeeds** — `SessionStore.noteSessionCookiesReplaced()`, called by
  `ReauthenticationViewModel.handleLoginComplete` and `ConnectViewModel
  .handleLoginComplete` **before** their confirming `GET users/me/`. `signIn` cannot
  be the only clearing point, because it runs only when that confirmation succeeds,
  while `WebLoginView.captureCookies` syncs the new session into
  `HTTPCookieStorage.shared` unconditionally and *earlier*. So a 5xx or a dropped
  connection on that one request left the app running **B's session under A's
  identity** — and *stably*, since B's cookies are valid and nothing 401s again to
  re-present the sheet, so it persisted until the next successful `/users/me/`. Three
  things go wrong in that state, and the middle one is not what it looks like: A's
  unsynced documents are listed to B (the disclosure `belongsToSession` exists to
  prevent — their content on screen, and any edit landing in their document); anything
  B creates or deletes is stamped `ownerUserID = A`, which is **deferred
  misattribution, not immunity** — all three replay passes gate on a live
  `client.currentUser()` rather than on this store, so nothing of B's is ever sent into
  *B's* account, but the record matches `belongsToSession` again the moment **A** signs
  in on this device and is then sent under A (B's document POSTed into A's account, B's
  queued deletion of A's document actually made), exactly as `belongsToSession`'s own
  comment warns; and Profile shows A's name and email inside B's session. Binding the
  clear to the handover makes the failure fail closed (nil is what every reader already
  handles). The cost, when the *same* account re-authenticates and the confirm blips, is
  that their local-only documents drop out of the lists and **all three** create affordances
  refuse to mint another — Home's `+`, `EditorViewModel.addSubpage` and
  `PagesTreeViewModel.addPage`, the latter two mattering more because neither screen can
  reach the retry from its own UI — until the identity is re-learned. Create records are
  protected unconditionally by `isPendingCreate`, so no *document* is lost — but that
  guarantee is about creates and does not generalise, and two neighbours key off the same
  owner. A **queued photo** was the one that could genuinely lose data:
  `pendingAttachmentDisplay` collapsed "unknown session" into "another account's", so the
  card declared the photo gone — over bytes `PendingAttachmentStore` holds the only copy of —
  and offered a Remove that deletes them, contradicting the rule `isAttachmentReplayable`
  states for the identical condition. Fixed here by giving that case its own non-destructive
  state, `PendingAttachmentDisplay.unattributable` (no claim, no actions; it may not render
  the photo either — an unknown session is not *proof* of the same account). **Queueing a new photo** refuses too
  (`DocumentSaveCoordinator.queueNativeAttachment` returns nil when the scope's owner is not the
  signed-in user, and the editor reports the generic upload failure) — fail-closed, nothing
  written, nothing lost. A **queued deletion** shares the collapse in
  `isListablePendingDelete`, deliberately left: the row
  stops drawing struck through and its tap opens the document instead of offering the undo.
  Meanwhile `isPendingDelete` fails closed on the current server when the owner is unknown or
  nil and is the editor's gate (`EditorViewModel.isDocumentPendingDelete`): the banner shows
  whenever it holds, its Undo only where `canUndoPendingDeleteForThisDocument` (scoped to
  `(serverOrigin, signedInUser.userID)`, like `cancelPendingDelete`) says it can act; and `hasPendingDeleteOnAnyServer` keeps
  device-wide protections (replica keep-sets, open-editor sync kicks, refusal cache guards)
  in place until identity resolves. Starting a **new** deletion
  in the window is a third case: `DocumentActions` needs a known owner to queue a tombstone, so
  a retryable failure surfaces the error instead of queueing — fail-closed, nothing lost. **Fail-closed needs a way back open**, or a
  transient blip strands the user until a relaunch: the store's other writers run at
  launch, after a *successful* re-auth, and on any Profile visit — none of which a user
  sitting on Home will hit — so `HomeViewModel
  .refreshSignedInUserIfUnknown` re-asks `/users/me/` while and only while the answer is
  missing, from `refresh()` and `syncPendingDrafts()` — pull-to-refresh, reconnect,
  foreground: the three paths that already mean "catch up". **It carries its own
  `schrift.workOffline` guard**, because it runs *ahead* of `load()` and so is not covered by
  `load()`'s early return — `HomeViewModel` is one of the three view models that honour the
  preference, and without it a pull made while the identity is unknown reaches the network —
  which in this mode is every such pull, since nothing arrives to make it known. Two things that
  guard does **not** mean: the preference is not app-wide (`RootView`'s launch task and
  `ProfileViewModel.load` both fetch `/users/me/` without reading it — pre-existing, and what
  keeps the withheld retry from stranding anyone), and inside the mode a dropped identity now
  has **no in-Home remedy**: rows stay hidden and `+` answers "Couldn't create a document"
  until a relaunch, a Profile visit, or turning the preference off and pulling. Accepted — the
  mode's promise is that a read path does not reach the network. Deliberately **not** from
  `load()`, which is wrong twice: a per-appearance `/users/me/` is more traffic than this
  rare case warrants, and several Home tests gate on *the first GET a load makes* while
  blocking `MockURLProtocol`'s single delivery thread, so a request inserted ahead of the
  list fetches stalls that thread and cascades into every test after it (36/64 failures,
  2833s, when tried). It bumps `signInGeneration` for the
  same reason `signIn` does: clearing the value is only half the job while
  `ProfileViewModel` holds an in-memory copy behind a sheet that never rebuilt it. It
  is deliberately **not** fired by opening or cancelling the sheet — no cookies changed
  hands there, so the dismissed-sheet contract (cached data keeps showing, the same
  reason this is not done at `noteSessionExpired`) still holds. Add any future
  account-scoped state to the private `forgetSignedInIdentity()` the three callers
  share, not to one of them.
- User **preferences** use `@AppStorage` / `UserDefaults` with the `schrift.`
  prefix (distinct from the `dev.llun.Schrift.` data-key prefix).
- Sensitive/auth state goes in the **Keychain**, never UserDefaults.
- **Session cookies persist in the Keychain** (`dev.llun.Schrift.sessionCookies`):
  `SessionStore.signIn` snapshots the server's cookies (as Codable
  `StoredCookie`s — the Django `sessionid` is session-only, so
  `HTTPCookieStorage` alone drops it when iOS kills the process) and
  `SessionStore.init` restores them into `HTTPCookieStorage.shared`
  synchronously, before RootView builds the API client. Deleted on sign-out.
  Never log cookie values; never add `kSecAttrSynchronizable`. Items are stored
  `…WhenUnlockedThisDeviceOnly` (a live session stays on the device that got it;
  the cost is one re-login after a device migration), re-applied on every
  delete-then-add `save` and back-filled onto pre-existing items by
  `SessionStore.init` via `KeychainStore.upgradeAccessibility`.
  The snapshot is **re-taken on every move to the background**
  (`refreshPersistedSessionCookies`, from RootView's `scenePhase` observer): the
  server rotates/extends its cookies mid-session, and a sign-in-only snapshot
  restored stale ones so every cold launch 401'd. It is skipped while
  `needsReauthentication` (the cookies are refused) and while a web login's
  cookies await confirmation (`cookiesAwaitingConfirmation`, set by
  `noteSessionCookiesReplaced`, cleared only by `signIn`/`signOut` — it must
  outlive a cancelled sheet, since they may be another account's and only
  `signIn` persists those), and never writes an empty set. That write runs as the scene backgrounds, while the device is
  still unlocked; a failure is swallowed and only costs the old behaviour.
  **If a Keychain read or write ever moves onto a background-task path** (none
  today) this must become `…AfterFirstUnlockThisDeviceOnly`, or a background
  launch reads nil and silently signs the user out.
- **A 401 is recovered silently first.** `noteSessionExpired` starts a hidden
  web login (`SilentReauthenticationView`, mounted invisibly by RootView while
  `isSilentlyReauthenticating`); the visible sheet is bound to
  `presentsReauthenticationSheet`, not `needsReauthentication`, and appears only
  via `escalateReauthentication(attempt:)`. *When* to escalate is
  `SilentReauthenticationAttempt` (tested, durations injected), fed by
  `WebLoginView`'s `WebLoginProgress`: at rest off the server (a finished IdP page
  or a failed load) for a 2 s grace that any new load cancels (superseded loads —
  `NSURLErrorCancelled`, WebKit 102 — are not stops), a failed confirmation, or the
  15 s timeout; `.reachedServer` (reported before the cookie hand-off) disarms both
  timers.
  Escalation names the attempt and is a no-op unless that silent attempt is
  running, so a late timer can't reopen an answered sheet or escalate a later
  attempt. After one failed silent attempt, or a 401 within
  `silentReauthenticationCooldown` (60 s) of a silent sign-in, expiries go
  straight to the sheet — the latter stops a refused-again session looping
  through hidden logins. `onSessionExpired` carries the refused request's
  start instant, and a 401 for a request issued before the last `signIn` is
  ignored (it was refused on the replaced cookies). Keep the hidden web view transparent, never
  `isHidden`: WebKit throttles hidden views.
- `DocumentContentCacheStore` is the one **file-based** store (full document
  bodies are too large for UserDefaults): one folder per account and, in it, per server
  (`ContentCache/<user id lowercased>/<SHA-256 hex of siteOrigin>/`, a digest so a long origin
  still fits one file name). The account is
  resolved from `SignedInUserStore` on every call so a long-lived instance follows an
  account change and reads nothing while the account is unknown; the server is the one the
  store is bound to (production builds it from `client.serverOrigin`, as drafts are), so a
  page id cached on one server is never shown on another; stateless over that folder, `isExcludedFromBackup` (the root
  too, which covers the account folders), every account's cleared on sign-out, never logged. A write that carries the
  sign-in it was fetched under (`save(_:during:)`) is dropped once another account, or no
  known account, is signed in; the same account re-logging in keeps receiving its own. Its eviction selection is a top-level
  pure free function (`contentCacheEvictions`), applied per account and server folder; the
  pages `OfflineLibrary` names (downloaded for offline) are exempt.
- **Work from before account scoping is assigned once, in `SchriftApp.init`** — before
  any sign-in can name an account: `PendingDraftStore.assignOwnersToEarlierDrafts()`
  and `DocumentContentCacheStore.moveEarlierBodiesIntoAccountFolder()` give it to the
  account signed in at that moment, and `assignServersToEarlierDrafts()` gives drafts
  with no server to the stored server (a native draft, a pending create's draft or one naming
  a queued photo to its own; ownerless drafts and the signed-in account's to the stored
  server — any other owned draft waits, shown nowhere, until its server next names that
  account (a confirmed sign-in, `/users/me/` on Home or Profile, or a repair while signed in)
  and files it; only an ownerless draft with no server ever stored
  stays set aside), each behind its own UserDefaults flag. With no account
  known, drafts are set aside (kept, shown to nobody) and flat cached bodies are
  deleted — so a first launch with a pending login handover, which forgets the account first,
  deletes that account's flat bodies (they re-download). Then
  `moveEarlierBodiesIntoServerFolders()` files each account's cached bodies under the server
  its own unsent work on that page names (a draft, queued deletion, create, photo or native
  replica with unsent edits; a queued deletion's server wins over other work, and other work
  on two servers names none). There is no stored-server fallback, for the signed-in account
  either: one account id can exist on two servers. The rest are deleted to re-download, except
  a body unsent work names (or a pending store or replica folder that does not read might),
  which stays in the account folder, read by nobody, until a confirmed sign-in, `/users/me/`
  or draft repair files it beside that account's drafts (`fileLooseBodies`). Its flag is set
  only after every file was moved, deleted or kept because readable unsent work names it, so a
  failed run, or one that kept a body while a pending store or replica folder did not read,
  retries next launch. Draft blobs that do not decode yet are recorded with that same account, which
  is what `recoverQuarantinedDrafts` gives their ownerless drafts. Unowned drafts an
  older build writes afterwards stay set aside.
- **"Continue reading" positions** (`ReadingPositionStore`,
  `dev.llun.Schrift.readingPositions`, one JSON blob in UserDefaults) remember which
  block was at the top of the screen when a document was left, so reopening scrolls
  back to it. Keyed by the signed-in account's id plus
  `readingPositionKey(serverOrigin:documentID:)` (no account known: nothing read or
  saved), capped to 200
  documents by the pure `recordingReadingPosition` (least recently saved evicted; the
  entry being written always survives), dates in milliseconds. A position is a block id
  plus `readingPositionFingerprint` — an FNV-1a hash of the block's normalised first 160
  characters, **not** `Hashable` (seeded per process) and **no document text** — because
  block ids are re-minted by every parse and only the fingerprint survives a relaunch.
  `readingPositionRestore` is the pure decision: id, else fingerprint (nearest to the old
  index among equals), else nothing, and nothing when the block is within the first two.
  **Cleared on sign-out** in RootView's `onSignOut` beside the content caches (it is
  reading history, not unsynced work, so unlike drafts it does not outlive the session).
  `ReadingPositionSession` (owned by `NativeDocumentNavigation`) decides the restore once per
  open and **writes nothing until it has** — before then the viewport is at the top and
  persisting would overwrite the very position about to be restored. Deciding and scrolling
  are separate (`beginRestore`, then `takeRestoreScroll` once the target block reports a
  frame, gated by the pure `readingRestoreScrollStep`, which judges the target against the
  blocks the surface *presents* — a hidden completed item is abandoned, never waited for —
  and waits only for a presented block's frame). No deep link addresses a position inside a
  document today; one would need to bypass the restore.
- **"Hide completed"** (`HideCompletedStore`, `dev.llun.Schrift.hideCompleted`, one JSON blob
  in UserDefaults) remembers the reading-mode checklist preference per document, so
  reopening a document it was turned on in starts with completed items hidden. Only the
  **on** state is stored — off is the default, so "Show completed" removes the entry
  rather than writing a false. Keyed by the signed-in account's id plus
  `readingPositionKey(serverOrigin:documentID:)` (no account known: nothing read or
  saved), capped to 200 documents by the pure `recordingHideCompleted` (least recently
  turned on evicted; the entry being written always survives), dates in milliseconds.
  Applied when the document opens, before the reading position is restored, which drops a
  place on a hidden item — presentation-only, no Yjs write; editing
  shows every block and never changes the stored choice. **Cleared on sign-out** in
  RootView's `onSignOut` beside `ReadingPositionStore` (reading history, not unsynced
  work), **removed when a deletion lands** (`DocumentSaveCoordinator.purgeLocalTraces`)
  and **moved onto the server id** when an offline-created page's create syncs (the
  migration tails), by the pure `movingHideCompleted` (an entry already under the
  server id wins).
- **The split view's last opened document** (`LastOpenedDocumentStore`,
  `dev.llun.Schrift.lastOpenedDocuments`, one JSON blob in UserDefaults) is the document the
  iPad/Mac split view reopens at launch instead of the blank "Select a document" page (beside
  which the iPad shows its list, upright too: `splitListVisibility`). Keyed
  by the signed-in account's id plus the normalised server origin (no account known: nothing
  read or saved), so one account never reopens another's document. `lastOpenedDocumentRestore`
  is the pure decision: nothing remembered does nothing; a document whose deletion is queued is
  forgotten; otherwise it resolves to the real `Document` row — never a synthetic one.
  `LastOpenedDocumentRestorer.restore` reuses a row the loaded lists or account-scoped cache
  already hold (and if the editor's own server load later returns 404/403, `onUnavailable`
  forgets it and returns to the blank page); otherwise — for a subpage, a row past the first
  page, or a search result — it fetches the real document by id (`GET documents/{id}/` via
  `DocsAPIClient.refusalRead`). A JSON 404/403 forgets it and keeps the blank page, and so does
  a page in the trash, which the server still answers its owner with a 200 (`Document.isInTrash`;
  a saved row opens first and is asked about then: it stays open, for any unsent edits, but is forgotten); any
  transient or offline failure keeps the blank page and leaves it remembered for the next
  launch. A selection already on screen (a deep link, a shared document) or made while the
  fetch is in flight wins (dropping the fetch result without touching the new selection), and
  the restore runs once per process, not per view: a split view rebuilt by a size-class change
  does not restore again. **Cleared on sign-out** in RootView's `onSignOut` beside the reading
  positions.
- **Recent searches** (`RecentSearchesStore`, `dev.llun.Schrift.recentSearches.<user id>`)
  are what one person typed: one list per account, nothing shown or stored while the
  account is unknown, and `SessionStore` clears every list on an account change (the same
  "not provably the same account" rule as the login web view's site data) and at sign-out —
  from `signIn` and `signOut`, **not** `forgetSignedInIdentity()`, which also runs when the
  same account re-logs in and would empty the list every time.
  The search screen re-reads the list when the session changes, and its Clear button empties the
  signed-in account's. A term is recorded by Return in the field and by opening a result (a
  tap into the undo of a queued deletion is not a search); a blank one records nothing, and
  nothing is recorded offline.
