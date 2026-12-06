import Foundation
import Observation
import Synchronization

/// How soon after a silent re-login a further 401 — from a request issued *after* it — is taken
/// as the fresh session being refused too, and sent to the sheet rather than retried silently.
let silentReauthenticationCooldown: Duration = .seconds(60)

/// Persists the signed-in state across launches: the chosen server URL
/// (UserDefaults), an authenticated flag, and — because the Django `sessionid`
/// is a session-only cookie that `HTTPCookieStorage` drops when iOS terminates
/// the process — a Keychain snapshot of the server's cookies, restored into the
/// shared cookie storage on init so the session survives an app kill.
@MainActor
@Observable
public final class SessionStore {
    private static let imageCacheSessionKey = "dev.llun.Schrift.imageCacheSessionID"
    private static let serverURLKey = "dev.llun.Schrift.serverURL"
    private static let authenticatedKeychainKey = "dev.llun.Schrift.isAuthenticated"
    private static let sessionCookiesKeychainKey = "dev.llun.Schrift.sessionCookies"
    /// The account the last confirmed sign-in named, and how many web logins have handed over
    /// cookies since: together they tell `signIn` whether the login web view's site data can
    /// still be the same account's. Persisted, because an unconfirmed handover outlives a relaunch.
    private static let webLoginConfirmedUserKey = "dev.llun.Schrift.webLoginConfirmedUser"
    private static let webLoginsSinceConfirmKey = "dev.llun.Schrift.webLoginsSinceConfirm"
    /// Raised when a web login starts handing over cookies; consumed (set `false`) once the
    /// restored snapshot is known to be the current session's — by `init` after a successful
    /// restore, by a sign-in or background refresh that saved the cookies — and removed by a
    /// sign-out. One-shot, unlike the counter: a launch that already forgot must not forget
    /// again, or an offline launch stays read-only for good.
    private static let forgetAccountAtLaunchKey = "dev.llun.Schrift.forgetAccountAtLaunch"

    private let userDefaults: UserDefaults
    private let keychain: KeychainStoring
    private let cookieStorage: CookieStoring
    /// Cleared when a login hands over its cookies, at sign-in and at sign-out — all three
    /// through `forgetSignedInIdentity`. Deliberately *not* on a mere expiry, and deliberately
    /// not left to `signIn` alone: see `noteSessionCookiesReplaced`.
    private let signedInUser: SignedInUserStore
    /// The Profile screen's offline copy of the account, cleared at exactly the same three
    /// moments and for the same reason: it is *displayed* before any fetch, so a kept entry
    /// would name the previous account on the new one's screen.
    private let cachedUser: CurrentUserCacheStore
    private let clearImageCache: () -> Void
    private let clearAttachmentCache: () -> Void
    private let clearMediaDropStaging: () -> Void
    private let endMediaPlayback: () -> Void
    private let clearWebCache: () -> Void
    private let clearWebSiteData: (_ includingCookies: Bool) -> Void
    /// Recent searches are what one person typed: every list is cleared on an account change
    /// and sign-out.
    private let clearRecentSearches: () -> Void
    private let clearDiagnostics: () -> Void
    /// Files the cached bodies the launch left loose for an account its server just named
    /// (`DocumentContentCacheStore.fileLooseBodies`).
    private let fileLooseCachedBodies: (_ owner: UUID, _ server: String) -> Void
    var imageCacheScope: String? { imageCacheSessionID?.uuidString }

    public private(set) var serverURL: URL?
    public private(set) var isAuthenticated: Bool
    /// A request hit a real 401 while signed in — the server session is dead
    /// and the user must re-authenticate. Observable (RootView presents the
    /// re-login sheet from it) but never persisted: a fresh launch re-derives
    /// it from the first failing request.
    public private(set) var needsReauthentication = false
    /// Whether the dead session is being recovered **in front of the user** (the re-login
    /// sheet) rather than silently. A 401 first tries a hidden web login
    /// (`isSilentlyReauthenticating`): the IdP usually still holds its own session in
    /// `WKWebsiteDataStore.default()`, so the OIDC round trip completes with no typing — and
    /// presenting that as a sheet is exactly what made a login popup flash up and vanish on
    /// its own at launch. Only when the silent attempt cannot finish (the IdP wants a password,
    /// a 2FA code, or never answers) does `escalateReauthentication()` turn this on.
    private(set) var isReauthenticationInteractive = false
    /// Set once a silent attempt has failed in this process, so a later 401 — after the user
    /// dismissed the sheet, say — goes straight to the sheet instead of spinning up another
    /// hidden login that is known not to complete. Cleared by `signIn`/`signOut`.
    private var silentReauthenticationExhausted = false
    /// Identifies the current re-authentication attempt; bumped by every `noteSessionExpired`
    /// that starts one. `escalateReauthentication(attempt:)` must name it, so a timer or task
    /// left over from an earlier attempt can never escalate a later one.
    public private(set) var reauthenticationAttempt = 0
    /// When a silent re-login last signed the session back in. A further 401 soon after means
    /// the fresh session is being refused anyway (one endpoint rejecting a session `/users/me/`
    /// accepts, say) — retrying silently would loop, each round forgetting and re-learning the
    /// account with nobody in the loop, so that 401 goes to the sheet instead.
    private var lastSilentSignIn: ContinuousClock.Instant?
    /// When `signIn` last ran. A 401 for a request issued before it was answered for the
    /// session that sign-in replaced, so it says nothing about the current one.
    private var lastSignIn: ContinuousClock.Instant?
    /// A web login has put cookies in the shared storage that no confirmation has accepted yet —
    /// possibly another account's. Only `signIn` may persist those, so the background refresh
    /// stays off until it (or `signOut`) runs; `needsReauthentication` alone is not enough,
    /// because cancelling the sheet clears it while those cookies are still live.
    private var cookiesAwaitingConfirmation = false
    /// Snapshot of `(forgetAccountAtLaunch, cookiesAwaitingConfirmation)` before a pending
    /// cookie switch raised both flags, so abandoning a switch that never wrote cookies restores
    /// the pre-switch state rather than leaving an offline relaunch forgetting the account.
    private var preSwitchState: (forgetAccountAtLaunch: Bool, cookiesAwaitingConfirmation: Bool)?
    /// The Keychain could not be read at launch (locked), so "signed out" here is not a known
    /// sign-out: the next sign-in treats the login web view's site data as someone else's.
    private var launchedWithUnreadableMarker = false
    /// RootView's sign-out is draining native saves before it calls `signOut`. A re-login
    /// finishing in that window would bump `signInGeneration` and RootView would drop the
    /// sign-out, so no re-login may complete until it ends (`endSignOut` or `signOut`).
    public private(set) var isSigningOut = false
    private let now: () -> ContinuousClock.Instant
    /// Bumped by `signIn` and by `noteSessionCookiesReplaced` — the two moments the session
    /// underneath a live screen can become a different account's — so a screen already on
    /// display can tell that the session it was
    /// showing has been replaced. Clearing the stores is only half of session-scoping the
    /// account row: `ProfileViewModel` is `@State` in `MainTabView`, which is **not** rebuilt
    /// across a re-login (the sheet is presented over it), so its in-memory user outlives the
    /// account it belongs to and needs a reason to be re-read. `ProfileScreen` keys its `.task`
    /// on this. Also bumped by `signOut`. Deliberately not bumped by an expiry or a cancel — that is a failure of a
    /// session, not a change of one, and the dismissed-sheet contract is that cached data
    /// keeps showing. Never persisted: what matters is only that it *changes* within a
    /// process, and a fresh launch rebuilds every screen anyway.
    public private(set) var signInGeneration = 0
    /// The account's request clock, readable from any thread (PR13a review V1,
    /// W1): it moves with every `signInGeneration` bump and again *before* a web
    /// login writes new cookies (`noteSessionCookiesWillChange`), so a request
    /// built off the main actor checks it right before it is sent.
    public nonisolated let generationClock = SignInGenerationClock()
    /// An opaque cache namespace, not an account id or credential. Persisted so
    /// image bytes survive offline relaunch; rotated whenever cookies change hands.
    public private(set) var imageCacheSessionID: UUID?

    /// The server address the last confirmed sign-in stored. Read it before constructing a store
    /// when it matters: `init` forgets an address carrying credentials while signed out.
    public static func storedServerURL(userDefaults: UserDefaults = .standard) -> URL? {
        userDefaults.url(forKey: serverURLKey)
    }

    /// A definite "no sign-in marker": a Keychain read that fails (the device locked) is not
    /// one. `SchriftApp.init` clears the login web view's store on it, once per launch — not
    /// here, since SwiftUI may construct this store again while a sign-in is under way.
    public static func hasNoSignInMarker(keychain: KeychainStoring = KeychainStore()) -> Bool {
        if case .success(nil) = Result(catching: { try keychain.load(forKey: authenticatedKeychainKey) }) {
            return true
        }
        return false
    }

    /// A web login handed over cookies and no confirmation accepted them before the app quit:
    /// the Keychain still holds the previous account's cookies, so an account learned from the
    /// new login's `/users/me/` must not outlive the launch. Forget it until `/users/me/` names
    /// the session the restored cookies belong to; nothing is deleted, only hidden until then.
    /// Once per launch, from `SchriftApp.init`: a store SwiftUI constructs again mid-session
    /// must not drop an account learned from the live cookies.
    ///
    /// One-shot: the flag stays pending here and is consumed by `init` once the cookie snapshot
    /// restores (or by `signIn`/the background refresh when they save it), so a transient
    /// Keychain read failure does not drop the warning. A later launch then keeps the account it
    /// re-learned from the restored cookies instead of staying read-only until the next sign-in.
    public static func forgetAccountAfterUnconfirmedHandover(userDefaults: UserDefaults = .standard) {
        guard isForgetPending(userDefaults) else { return }
        SignedInUserStore(userDefaults: userDefaults).clear()
        CurrentUserCacheStore(userDefaults: userDefaults).clear()
    }

    /// Whether an unconfirmed handover is on record. A build that predates the flag recorded it
    /// only in the counter, so an absent flag with a non-zero counter is pending too; an explicit
    /// `false` is not, whatever the counter says.
    private static func isForgetPending(_ userDefaults: UserDefaults) -> Bool {
        if userDefaults.object(forKey: forgetAccountAtLaunchKey) != nil {
            return userDefaults.bool(forKey: forgetAccountAtLaunchKey)
        }
        return userDefaults.integer(forKey: webLoginsSinceConfirmKey) > 0
    }

    public init(
        userDefaults: UserDefaults = .standard,
        keychain: KeychainStoring = KeychainStore(),
        cookieStorage: CookieStoring = HTTPCookieStorage.shared,
        signedInUser: SignedInUserStore? = nil,
        // The image cache, media staging and playback are UIKit stores in the app, which passes
        // them in (SchriftApp); the package's other platforms have none.
        clearImageCache: @escaping () -> Void = {},
        clearAttachmentCache: @escaping () -> Void = { AttachmentCacheStore().removeAll() },
        clearMediaDropStaging: @escaping () -> Void = {},
        endMediaPlayback: @escaping () -> Void = {},
        clearWebCache: @escaping () -> Void = {
            #if canImport(WebKit)
                clearWebLoginCache()
            #endif
        },
        clearWebSiteData: @escaping (_ includingCookies: Bool) -> Void = {
            #if canImport(WebKit)
                clearWebLoginSiteData(includingCookies: $0)
            #endif
        },
        clearRecentSearches: (() -> Void)? = nil,
        clearDiagnostics: @escaping () -> Void = { NativeEditorDiagnosticsStore.shared.reset() },
        fileLooseCachedBodies: ((_ owner: UUID, _ server: String) -> Void)? = nil,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock.now }
    ) {
        self.clearImageCache = clearImageCache
        self.clearAttachmentCache = clearAttachmentCache
        self.clearMediaDropStaging = clearMediaDropStaging
        self.endMediaPlayback = endMediaPlayback
        self.clearWebCache = clearWebCache
        self.clearWebSiteData = clearWebSiteData
        self.clearRecentSearches = clearRecentSearches ?? { RecentSearchesStore(userDefaults: userDefaults).clear() }
        self.clearDiagnostics = clearDiagnostics
        self.fileLooseCachedBodies =
            fileLooseCachedBodies ?? {
                DocumentContentCacheStore(serverOrigin: $1, userDefaults: userDefaults).fileLooseBodies(of: $0)
            }
        self.now = now
        self.userDefaults = userDefaults
        self.keychain = keychain
        self.cookieStorage = cookieStorage
        // Defaults to the same `userDefaults` this store was given, so a test that isolates
        // one isolates both.
        self.signedInUser = signedInUser ?? SignedInUserStore(userDefaults: userDefaults)
        self.cachedUser = CurrentUserCacheStore(userDefaults: userDefaults)
        self.serverURL = userDefaults.url(forKey: Self.serverURLKey)
        let marker = Result { try keychain.load(forKey: Self.authenticatedKeychainKey) }
        self.isAuthenticated = (try? marker.get()) != nil
        // Only a marker the Keychain says is absent: one it could not read (a locked device) may belong
        // to a session that is signed in, and that session needs its address at the next launch.
        if case .success(nil) = marker, let stored = serverURL, urlHasCredentials(stored) {
            self.serverURL = nil
            userDefaults.removeObject(forKey: Self.serverURLKey)
        }
        if case .failure = marker { launchedWithUnreadableMarker = true }
        // Synchronous, so the cookies are back in the shared storage before
        // RootView builds the API client and the first request fires.
        if isAuthenticated {
            let existing = userDefaults.string(forKey: Self.imageCacheSessionKey).flatMap(UUID.init(uuidString:))
            let namespace = existing ?? UUID()
            imageCacheSessionID = namespace
            // State initializers can run again while SwiftUI constructs a view. A redundant
            // defaults write invalidates AppStorage and can keep the first scene rendering.
            if existing == nil {
                // An unconfirmed cookie handover clears the persisted key until /users/me/ confirms;
                // if the app relaunches before confirmation, wipe any unscoped attachments left by it.
                clearAttachmentCache()
                // The login web view cached that unconfirmed account's pages too.
                clearWebCache()
                userDefaults.set(namespace.uuidString, forKey: Self.imageCacheSessionKey)
            }
            // A session stored by a build that predates the ThisDeviceOnly
            // accessibility class would otherwise keep the weaker one for as long
            // as it stays valid — which is indefinitely, since nothing re-saves
            // until sign-out or a 401. Best-effort and idempotent.
            keychain.upgradeAccessibility(forKey: Self.authenticatedKeychainKey)
            keychain.upgradeAccessibility(forKey: Self.sessionCookiesKeychainKey)
            // Consume the forget flag only once the snapshot is back: a transient read failure
            // must leave it pending so the next launch forgets again.
            if restoreSessionCookies(), Self.isForgetPending(userDefaults) {
                userDefaults.set(false, forKey: Self.forgetAccountAtLaunchKey)
            }
            // Whatever an older build, or an unconfirmed login to another host, left in the jar.
            if let serverURL { pruneCookies(in: cookieStorage, keepingFor: serverURL) }
        }
    }

    /// `userID` is the confirming `/users/me/`'s answer. It is remembered before
    /// `signInGeneration` moves, so a screen reopening on the bump (a native
    /// replica's owner check) already knows whose session this is.
    public func signIn(serverURL: URL, userID: UUID? = nil) throws {
        userDefaults.set(serverURL, forKey: Self.serverURLKey)
        try keychain.save(Data([1]), forKey: Self.authenticatedKeychainKey)
        // Unless this is provably the account whose session the login web view last held, with
        // no other web login in between, drop that view's site data; cookies stay, for single
        // sign-on. Signed out, only a confirmed sign-in still on record (no sign-out ran, e.g. a
        // launch that could not read the Keychain) can differ; after a sign-out there is none.
        let confirmedUserID = userDefaults.string(forKey: Self.webLoginConfirmedUserKey).flatMap(UUID.init)
        let webLogins = userDefaults.integer(forKey: Self.webLoginsSinceConfirmKey)
        let hasConfirmedRecord = userDefaults.object(forKey: Self.webLoginConfirmedUserKey) != nil
        let provablySameAccount = confirmedUserID != nil && confirmedUserID == userID
        if webLogins > 1
            || (!provablySameAccount && (isAuthenticated || hasConfirmedRecord || launchedWithUnreadableMarker))
        {
            clearWebSiteData(false)
            clearRecentSearches()
        }
        // "" records a confirmed sign-in by an account nobody can name.
        userDefaults.set(userID?.uuidString ?? "", forKey: Self.webLoginConfirmedUserKey)
        userDefaults.removeObject(forKey: Self.webLoginsSinceConfirmKey)
        launchedWithUnreadableMarker = false
        // Invalidate the old disk namespace before saving replacement cookies,
        // so an interruption cannot restore new credentials with old images.
        forgetSignedInIdentity()
        signedInUser.remember(userID)
        // Drafts from before servers were recorded that the launch left for this account, now that
        // the server has named it.
        if let userID, let origin = siteOrigin(for: serverURL) {
            PendingDraftStore(userDefaults: userDefaults, serverOrigin: origin).assignServerToDraftsOf(userID)
            fileLooseCachedBodies(userID, origin)
        }
        let cookiesPersisted = persistSessionCookies(for: serverURL)
        // The forget flag goes only with the cookies it was raised for: a failed snapshot leaves
        // the previous account's cookies in the Keychain, so the next launch must still forget
        // this id rather than pair it with them.
        userDefaults.set(!cookiesPersisted, forKey: Self.forgetAccountAtLaunchKey)
        self.serverURL = serverURL
        self.isAuthenticated = true
        // Serves a fresh login, a completed re-login sheet and a completed silent re-login.
        let signedInAt = now()
        lastSignIn = signedInAt
        lastSilentSignIn = isSilentlyReauthenticating ? signedInAt : nil
        endReauthentication()
        silentReauthenticationExhausted = false
        cookiesAwaitingConfirmation = false
        preSwitchState = nil
        // **Forget who was signed in, here rather than at expiry.** This is the moment a
        // possibly-different account takes over the session, which is exactly when a kept id
        // becomes a disclosure: it would list the previous user's unsynced documents to the
        // new one, who could open and type into them — and the record still carries the first
        // user's `ownerUserID`, so those edits would eventually be POSTed into *their*
        // account. Refreshing after re-auth is not enough on its own, because that fetch can
        // fail; nil fails closed, and nothing local is listed until the server says whose
        // session this is.
        //
        // Clearing at `noteSessionExpired` instead would close the same window and also empty
        // the local section for a user who merely hit a transient 401 — or who dismissed the
        // sheet, whose documented contract is that cached data keeps showing — with no
        // message and nothing to re-fetch it until a Profile visit. Same safety, strictly more
        // collateral, so it is done here.
        // Only a namespace paired with the successfully saved cookie snapshot
        // may survive relaunch. A failed handover/Keychain write must not let
        // this account's images display with the previous restored cookies.
        if cookiesPersisted, let imageCacheSessionID {
            userDefaults.set(imageCacheSessionID.uuidString, forKey: Self.imageCacheSessionKey)
        }
        // Tell screens that survived the sheet to re-read what they are showing.
        signInGeneration += 1
        generationClock.advance()
    }

    /// A web login hands its captured cookies to the shared storage — call it *before* the
    /// confirming `/users/me/`, never after.
    ///
    /// `signIn` cannot be the only place the previous account is forgotten, because it runs
    /// only if that confirmation succeeds, while this handover writes the new session into the
    /// shared cookie storage earlier, whatever the confirmation then does. A 5xx or a dropped
    /// connection on that single request therefore left the app running **B's session under A's
    /// identity** — and stably so, since B's cookies are valid and nothing 401s again to
    /// re-present the sheet. In that state A's unsynced documents are listed to B (the
    /// disclosure `belongsToSession` exists to prevent), everything B creates or deletes is
    /// stamped `ownerUserID = A`, and Profile shows A's name and email inside B's session.
    ///
    /// **A misattributed record is deferred, not defused.** Every replay pass compares it
    /// against a live `/users/me/` rather than against this store, so nothing of B's is ever
    /// sent into *B's* account — but the record matches `belongsToSession` again the moment
    /// **A** signs in on this device, and is then sent under A: B's document POSTed into A's
    /// account, B's queued deletion of A's document actually made. That is the outcome
    /// `belongsToSession` already warns about — "the edit lands in *their* document when they
    /// sign back in".
    ///
    /// Binding the clear to the cookie handover instead of to the confirmation makes the
    /// failure mode fail closed: the identity is unknown until the server names it, which is
    /// what every reader already handles (see `SignedInUserStore`). The cost when the *same*
    /// account re-authenticates and the confirm blips is that their local-only documents drop
    /// out of the lists, and `+` refuses to mint another, until the identity is re-learned —
    /// the records themselves are protected unconditionally by `isPendingCreate`, so nothing
    /// is lost, and `HomeViewModel.refreshSignedInUserIfUnknown` re-asks on the next
    /// pull-to-refresh, reconnect or foreground rather than leaving it to a relaunch. That is
    /// strictly the smaller harm.
    ///
    /// Deliberately *not* called when the sheet is opened, nor when it is cancelled before the
    /// web view completes: no cookies changed hands in either case, so the "a dismissed sheet
    /// keeps showing what it showed" contract — the same reason this is not done at
    /// `noteSessionExpired` — still holds there. It deliberately does **not** hold for a sheet
    /// that *completed* a login and then failed its confirmation: cookies did change hands, so
    /// the cached profile goes with them, and that is the point rather than a side effect.
    /// A web login is about to write a (possibly different) account's cookies
    /// into the shared storage (PR13a review W1): from now until the handover
    /// completes no request bound to the previous session passes, and none
    /// bound while switching does either.
    @discardableResult
    public func noteSessionCookiesWillChange() -> SignInGenerationClock.Token {
        if preSwitchState == nil {
            preSwitchState = (Self.isForgetPending(userDefaults), cookiesAwaitingConfirmation)
        }
        // Before the write: a process death between it and the counter bump would otherwise
        // leave nothing to trigger the forget on the next launch.
        userDefaults.set(true, forKey: Self.forgetAccountAtLaunchKey)
        // The cookies about to be written may be another account's, so the background refresh
        // must not persist them in the gap before `noteSessionCookiesReplaced` runs.
        cookiesAwaitingConfirmation = true
        return generationClock.beginSwitch()
    }

    /// The login that announced `token` never handed cookies over (dismantled or timed out).
    /// Ends the switch if it is still the pending one and restores the pre-switch launch-forget
    /// and confirmation-pending flags since no cookies changed hands.
    @discardableResult
    public func abandonSessionCookiesChange(_ token: SignInGenerationClock.Token) -> Bool {
        guard generationClock.abandonSwitch(token) else { return false }
        if let saved = preSwitchState {
            preSwitchState = nil
            userDefaults.set(saved.forgetAccountAtLaunch, forKey: Self.forgetAccountAtLaunchKey)
            cookiesAwaitingConfirmation = saved.cookiesAwaitingConfirmation
        }
        return true
    }

    /// Returns false, having written and forgotten nothing, when a later login superseded this
    /// one or its switch already ended: the latest login wins, and an earlier one finishing
    /// late must not overwrite its cookies or the identity it is about to confirm.
    @discardableResult
    public func noteSessionCookiesReplaced(
        _ token: SignInGenerationClock.Token, cookies: [HTTPCookie], for serverURL: URL
    ) -> Bool {
        guard generationClock.endSwitch(token) else { return false }
        preSwitchState = nil
        syncCookies(cookies, for: serverURL, into: cookieStorage)
        noteWebLoginHandedOver()
        cookiesAwaitingConfirmation = true
        forgetSignedInIdentity()
        // The identity may have changed under screens that survived the sheet, exactly as at
        // `signIn` — clearing the stores is only half of scoping the account row to the session.
        signInGeneration += 1
        return true
    }

    /// The cookies the login web view just handed over, to seed the confirmation's own store:
    /// those for the API base, so a cookie scoped to `/api/` comes along with the root-path ones.
    public func sessionCookies(for serverURL: URL) -> [HTTPCookie] {
        serverCookies(
            cookieStorage.cookies(for: serverURL.appendingPathComponent("api/v1.0/")) ?? [], host: serverURL.host ?? "")
    }

    /// Mirrors a confirmation's store into the shared one: `handover` (what seeded it) minus
    /// what the server deleted, plus what it set. Call it only once the login is known to be
    /// current: a stale confirmation's cookie must never replace a later login's session.
    /// `setCookies(_:for:)`, never `setCookie(_:)`: a cookie for another domain is dropped, and
    /// `serverCookies(_:host:)` drops a parent-domain cookie the server's own cookie shadows; the
    /// jar is then pruned to the server's cookies.
    public func installConfirmationCookies(
        _ cookies: [HTTPCookie], replacing handover: [HTTPCookie], for serverURL: URL
    ) {
        let cookies = serverCookies(cookies, host: serverURL.host ?? "")
        for cookie in handover
        where !cookies.contains(where: {
            $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path
        }) {
            cookieStorage.deleteCookie(cookie)
        }
        cookieStorage.setCookies(cookies, for: serverURL, mainDocumentURL: nil)
        pruneCookies(in: cookieStorage, keepingFor: serverURL)
    }

    /// Everything that answers *whose session is this*, forgotten together. One body, so a
    /// later piece of account-scoped state has one place to be added rather than three.
    private func forgetSignedInIdentity() {
        let namespace = UUID()
        imageCacheSessionID = namespace
        // Cookie handover precedes /users/me confirmation. Keep its new
        // namespace memory-only until signIn saves the matching cookies.
        userDefaults.removeObject(forKey: Self.imageCacheSessionKey)
        clearImageCache()
        clearAttachmentCache()
        clearMediaDropStaging()
        // The player and its staged copies: nothing of this account plays or stays after it.
        endMediaPlayback()
        clearWebCache()
        clearDiagnostics()
        signedInUser.clear()
        // The account's displayed profile goes with the id — it is *displayed* before any
        // fetch, so a kept entry would name the previous account on the new one's screen.
        // (Why none of this happens at a mere expiry is `signIn`'s comment above: a dismissed
        // re-login sheet must keep showing what it already showed.)
        cachedUser.clear()
    }

    /// Also unmounts any re-login web view now, so none is still answering the IdP when the
    /// sign-out wipes the web view's store (an abandoned sign-out re-raises on the next 401).
    public func beginSignOut() {
        isSigningOut = true
        endReauthentication()
    }

    /// A stale re-login (see `ReauthenticationViewModel`) will not confirm. Since `WebLoginView`
    /// no longer writes the shared cookie store, a superseded token does nothing; a still-current
    /// token ends its switch, clears WebKit's site data when signed out (leaving the shared store
    /// alone), or forgets the identity without bumping `signInGeneration` while a sign-out drains.
    public func discardStaleLoginCookies(_ token: SignInGenerationClock.Token) {
        guard abandonSessionCookiesChange(token) else { return }
        guard isAuthenticated else {
            clearWebSiteData(true)
            return
        }
        noteWebLoginHandedOver()
        cookiesAwaitingConfirmation = true
        forgetSignedInIdentity()
    }

    private func noteWebLoginHandedOver() {
        userDefaults.set(true, forKey: Self.forgetAccountAtLaunchKey)
        userDefaults.set(
            userDefaults.integer(forKey: Self.webLoginsSinceConfirmKey) + 1, forKey: Self.webLoginsSinceConfirmKey)
    }

    /// The sign-out finished or was abandoned.
    public func endSignOut() { isSigningOut = false }

    public func signOut() throws {
        isSigningOut = false
        // Belt-and-braces beside `RootView`'s own clear: a second sign-out path added later
        // should not have to remember this one.
        forgetSignedInIdentity()
        // An intentional sign-out: everything the login web view keeps, cookies and the IdP's
        // single sign-on included, so the next person on the device has to sign in themselves.
        clearWebSiteData(true)
        clearRecentSearches()
        // Every cookie here, whichever server it was for.
        cookieStorage.removeCookies(since: .distantPast)
        userDefaults.removeObject(forKey: Self.webLoginConfirmedUserKey)
        userDefaults.removeObject(forKey: Self.webLoginsSinceConfirmKey)
        userDefaults.removeObject(forKey: Self.forgetAccountAtLaunchKey)
        // A session change like any other: a native editor still mounted closes and reopens
        // (read-only, no account) instead of typing on under a forgotten identity.
        signInGeneration += 1
        generationClock.advance()
        // The cookie snapshot first, and the sign-out finishes even if the marker delete fails:
        // a relaunch then finds the marker but no cookies, and asks for a password.
        try? keychain.delete(forKey: Self.sessionCookiesKeychainKey)
        let markerDelete = Result { try keychain.delete(forKey: Self.authenticatedKeychainKey) }
        endReauthentication()
        silentReauthenticationExhausted = false
        lastSilentSignIn = nil
        lastSignIn = nil
        cookiesAwaitingConfirmation = false
        preSwitchState = nil
        isAuthenticated = false
        // The address is plain text on disk: one stored with credentials, before the address field
        // refused them, is not kept once nobody is signed in with it.
        if let stored = serverURL, urlHasCredentials(stored) {
            serverURL = nil
            userDefaults.removeObject(forKey: Self.serverURLKey)
        }
        imageCacheSessionID = nil
        userDefaults.removeObject(forKey: Self.imageCacheSessionKey)
        try markerDelete.get()
    }

    /// Called (via the API client's `onSessionExpired` hook) whenever any
    /// request 401s. Idempotent, so concurrent 401s from several view models
    /// start re-authentication exactly once.
    ///
    /// An expiry recovers **silently** (see `isReauthenticationInteractive`) unless a silent
    /// attempt has already failed in this process, or one signed in less than
    /// `silentReauthenticationCooldown` ago — then it goes straight to the sheet. A 401 that
    /// lands while a recovery is already under way changes nothing — in particular it never
    /// turns a silent attempt into a sheet. A 401 for a request issued before the last sign-in
    /// (`requestStartedAt`) is ignored outright: it was refused on the cookies that sign-in
    /// replaced — a slow request in flight across a silent re-login, say — and reading it as
    /// the new session failing would put up the very sheet the silent attempt just avoided.
    public func noteSessionExpired(requestStartedAt: ContinuousClock.Instant? = nil) {
        // A sign-out under way ends the session anyway; no re-login may start under it.
        guard isAuthenticated, !needsReauthentication, !isSigningOut else { return }
        if let requestStartedAt, let lastSignIn, requestStartedAt < lastSignIn { return }
        let silentJustSucceeded = lastSilentSignIn.map { now() - $0 < silentReauthenticationCooldown }
        reauthenticationAttempt += 1
        needsReauthentication = true
        isReauthenticationInteractive = silentReauthenticationExhausted || silentJustSucceeded == true
    }

    /// A hidden web login is recovering the session; RootView mounts it invisibly.
    public var isSilentlyReauthenticating: Bool { needsReauthentication && !isReauthenticationInteractive }

    /// The re-login sheet is up. RootView's sheet binding reads this, not `needsReauthentication`.
    public var presentsReauthenticationSheet: Bool { needsReauthentication && isReauthenticationInteractive }

    /// The silent attempt could not finish on its own — it stopped on the IdP's login page, its
    /// confirmation failed, or it ran out of time — so ask the user. A no-op unless a silent
    /// attempt is actually running, so a late timeout can neither re-open a sheet the user just
    /// answered nor raise one after a successful silent sign-in.
    public func escalateReauthentication(attempt: Int) {
        guard isSilentlyReauthenticating, attempt == reauthenticationAttempt, !isSigningOut else { return }
        silentReauthenticationExhausted = true
        isReauthenticationInteractive = true
    }

    /// User dismissed the re-login sheet without signing in. Cached data keeps
    /// showing; the next failing request re-raises the flag.
    public func cancelReauthentication() {
        endReauthentication()
    }

    private func endReauthentication() {
        needsReauthentication = false
        isReauthenticationInteractive = false
    }

    /// Re-snapshots the server's cookies into the Keychain when they differ from the stored
    /// copy. Called when the app goes to the background — the last moment before iOS may
    /// terminate the process and `HTTPCookieStorage` drops the session-only `sessionid`.
    ///
    /// Without it the snapshot only ever held what the server set at sign-in. Every
    /// `Set-Cookie` the server sent afterwards — a rotated session key, or Django pushing a
    /// session cookie's `Expires` forward as the session is used — lived only in memory, so a
    /// relaunch restored the **sign-in-time** cookie: an expiry long past (`validStoredCookies`
    /// drops it) or a value the server had replaced. The first request then 401'd on a session
    /// that was perfectly alive, and the app had to log in again at every cold launch.
    ///
    /// Skipped while a re-authentication is pending (the cookies on hand are the ones the server
    /// just refused) and while a web login's cookies await confirmation — they may be another
    /// account's, which only `signIn` may persist (it also pairs them with a fresh image-cache
    /// namespace); that state outlives a cancelled sheet. An empty cookie set never overwrites a
    /// stored one.
    public func refreshPersistedSessionCookies() {
        guard isAuthenticated, !needsReauthentication, !cookiesAwaitingConfirmation, let serverURL else { return }
        let cookies = persistableCookies(for: serverURL).map(StoredCookie.init)
        guard !cookies.isEmpty else { return }
        let stored = (try? keychain.load(forKey: Self.sessionCookiesKeychainKey))
            .flatMap { try? JSONDecoder().decode([StoredCookie].self, from: $0) }
        guard stored.map(Set.init) != Set(cookies) else { return }
        // A confirmed session's cookies are now saved, so the launch forget has nothing left to
        // protect: a sign-in whose snapshot failed is covered by this later write.
        if persistSessionCookies(for: serverURL) {
            userDefaults.set(false, forKey: Self.forgetAccountAtLaunchKey)
        }
    }

    // MARK: - Session cookie persistence

    /// Snapshots the cookies currently applicable to `serverURL` (the fresh
    /// `sessionid` + `csrftoken` the login web view just synced into the shared
    /// storage; IdP-host cookies stay in WebKit's own store) into the Keychain.
    /// Encoded with a bare JSONEncoder — this is Keychain data, not an API
    /// payload, so the `.docsAPI` decoder's conventions don't apply.
    private func persistSessionCookies(for serverURL: URL) -> Bool {
        let cookies = persistableCookies(for: serverURL).map(StoredCookie.init)
        guard let data = try? JSONEncoder().encode(cookies) else { return false }
        do {
            try keychain.save(data, forKey: Self.sessionCookiesKeychainKey)
            return true
        } catch { return false }
    }

    /// Restores the Keychain cookie snapshot into the cookie storage. Any
    /// failure (missing entry, undecodable data) restores nothing — the first
    /// request then 401s and the normal re-login path takes over. Returns
    /// whether the snapshot was read, so `init` only consumes the forget flag
    /// once the cookies it protects are actually back.
    @discardableResult
    private func restoreSessionCookies() -> Bool {
        guard let serverURL, let data = try? keychain.load(forKey: Self.sessionCookiesKeychainKey),
            let stored = try? JSONDecoder().decode([StoredCookie].self, from: data)
        else { return false }
        // A snapshot from a build that kept every cookie: only the server's go back.
        syncCookies(validStoredCookies(stored).compactMap(\.httpCookie), for: serverURL, into: cookieStorage)
        return true
    }

    /// The server's cookies in the shared storage on every path (an `/api/`-scoped one included),
    /// by the same rule as the login handover.
    private func persistableCookies(for serverURL: URL) -> [HTTPCookie] {
        serverCookies(cookieStorage.cookies ?? [], host: serverURL.host ?? "")
    }

}

/// The sign-in generation as a value any thread can read synchronously
/// (`SessionStore.generationClock`): an upload started under one generation
/// is never sent under another (PR13a review V1).
public final class SignInGenerationClock: Sendable {
    /// One login's announced cookie write: the tick its switch began at. Ticks only grow, so no
    /// two switches share one.
    public struct Token: Hashable, Sendable {
        let sequence: Int
        /// Never matches any pending switch (`beginSwitch` starts at 1).
        public static let stale = Token(sequence: 0)
    }

    private struct State {
        var tick = 0
        /// The switch under way, if any — always the latest login's. The latest login wins: a
        /// new announcement supersedes an earlier one rather than waiting behind it, so an
        /// earlier login finishing late can neither block the later one nor end its switch.
        var pendingSwitch: Int?
    }

    private let state = Mutex(State())
    var current: Int { state.withLock { $0.tick } }
    /// A `signInGeneration` bump: the handover (if any) is over, and every switch announced
    /// before it is ended — a login that lands after this can no longer end a later one's.
    func advance() {
        state.withLock {
            $0.tick += 1
            $0.pendingSwitch = nil
        }
    }
    /// New cookies are about to be written (W1): every earlier request is stale, nothing
    /// passes until this switch ends, and any earlier login's switch is superseded.
    @discardableResult
    func beginSwitch() -> Token {
        state.withLock {
            $0.tick += 1
            $0.pendingSwitch = $0.tick
            return Token(sequence: $0.tick)
        }
    }
    /// This login may write its cookies: true only while its switch is still the pending one.
    /// False — and nothing moves — for a login superseded by a later one or already ended.
    @discardableResult
    func endSwitch(_ token: Token) -> Bool {
        state.withLock {
            guard $0.pendingSwitch == token.sequence else { return false }
            $0.pendingSwitch = nil
            $0.tick += 1
            return true
        }
    }
    /// This login will never hand its cookies over (its web view went away, its capture hung):
    /// its switch ends if it is still the pending one, exactly as `endSwitch`.
    @discardableResult
    func abandonSwitch(_ token: Token) -> Bool { endSwitch(token) }
    /// True while nothing moved the clock since this was made and no switch is under way.
    public func isCurrent() -> @Sendable () -> Bool {
        let start = current
        return { [self] in state.withLock { $0.tick == start && $0.pendingSwitch == nil } }
    }
}
