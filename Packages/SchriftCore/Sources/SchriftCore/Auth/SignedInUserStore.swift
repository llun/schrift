import Foundation

/// The signed-in account's server id, remembered across launches.
///
/// **This exists because offline document creation cannot work without it.** A record minted by
/// `DocumentSaveCoordinator.createLocalDocument` carries a non-optional `ownerUserID`, and that
/// id is what `belongsToSession` tests before the replay will either *list* a local document or
/// *send* it — so a record whose owner is unknown is kept and protected but shown to nobody and
/// replayed never. The id itself is only ever learned from `/users/me/`, which is a network
/// call. Launching in airplane mode — the entire point of the feature — would therefore yield
/// no id, no mintable record, and an empty list.
///
/// Failing closed there is correct (see `isReplayable`: "I don't know whose this is" must never
/// resolve to "anyone may send it"), so the fix is not to relax that test but to make the
/// answer available offline. Anything that successfully fetches the current user writes it
/// through here.
///
/// Not in the Keychain, deliberately. This is an account *identifier*, not a credential: it
/// grants nothing, it is already stored in plain UserDefaults on the server-URL side
/// (`dev.llun.Schrift.serverURL`), and putting it behind `…WhenUnlockedThisDeviceOnly` would
/// make it unreadable exactly when a background launch needs it. The credential — the session
/// cookies — stays in the Keychain where it belongs.
/// Deliberately **not** `@Observable`, and deliberately not caching the value in memory. Nothing
/// renders it, and it has several writers (any successful `/users/me/`) and several readers
/// (whoever is about to mint or list a local document), built at different times. A cached
/// `private(set) var` would let a reader constructed before the first write keep answering nil
/// forever — the same "two instances of one store silently disagree" shape that costs content
/// elsewhere in this subsystem. Reading through on every access makes that unrepresentable, and
/// the read is one `UserDefaults` string lookup on a path that already does file I/O.
public struct SignedInUserStore {
    private static let key = "dev.llun.Schrift.signedInUserID"
    private static let epochKey = "dev.llun.Schrift.signedInUserEpoch"

    private let userDefaults: UserDefaults

    public init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
    }

    public var userID: UUID? {
        userDefaults.string(forKey: Self.key).flatMap(UUID.init(uuidString:))
    }

    /// Moves at every `clear()`, the moments a session changes hands. A
    /// `/users/me/` writer captures it before its await and remembers the answer
    /// only if it has not moved, so account A's late response never names B.
    public var epoch: Int { userDefaults.integer(forKey: Self.epochKey) }

    public var session: SignedInSession { SignedInSession(userID: userID, epoch: epoch) }

    /// Write through from any successful `/users/me/`. Idempotent, and a nil id (the field is
    /// Optional on the wire) is ignored rather than clearing a good value — a server that omits
    /// it on one response has told us nothing about the account.
    public func remember(_ id: UUID?) {
        guard let id else { return }
        userDefaults.set(id.uuidString, forKey: Self.key)
    }

    /// Called at three moments — when a web login hands over its cookies
    /// (`noteSessionCookiesReplaced`), at sign-in, and at sign-out. The first two go through
    /// `SessionStore.forgetSignedInIdentity`; sign-out reaches it that way *and* directly from
    /// `RootView`'s own belt-and-braces clear.
    /// Records outlive a sign-out on purpose — for a document that exists
    /// nowhere else, the record and its draft are the only copies — and what makes that safe is
    /// the record's *own* `ownerUserID`, which is compared against whoever signs in next. This
    /// store answering nil afterwards is exactly right: the next session must learn the id from
    /// the server before anything of the previous user's is listed or sent.
    public func clear() {
        userDefaults.removeObject(forKey: Self.key)
        userDefaults.set(epoch &+ 1, forKey: Self.epochKey)
    }
}

/// Who was signed in when some work started, so that work can tell, when it settles, whether
/// it still belongs to the session in front of it.
public struct SignedInSession: Equatable, Sendable {
    public let userID: UUID?
    public let epoch: Int

    /// Whether a known account other than this session's is now signed in — including any
    /// account at all, when this session never knew whose it was. Unknown now is not another
    /// account: the page waits, read-only, until it is named.
    public func isAnotherAccount(than now: SignedInSession) -> Bool {
        guard let current = now.userID else { return false }
        return userID != current
    }

    /// Whether this session's account is the one in front of it now, so the screen may read on
    /// its behalf: the same known account, or — loaded while no account was known, and still
    /// none — the same read-only unknown session, which may show the server copy but has nothing
    /// of anyone's to read or write.
    public func isCurrent(now: SignedInSession) -> Bool {
        userID == now.userID
    }

    /// Whether `now` is still this sign-in, under a known account. The same known account is
    /// still this sign-in even after a re-login moved the epoch (a silent re-auth of the same
    /// user); a session that never knew its account falls back to the epoch, since only the
    /// same sign-in can still be it.
    func isStill(_ now: SignedInSession) -> Bool {
        guard let current = now.userID else { return false }
        guard let userID else { return now.epoch == epoch }
        return userID == current
    }

    /// Whether a list loaded under this session is still the account's in front of it `now`, so
    /// a next page may join it: the same known account, or — loaded while none was known — the
    /// same sign-in, whether or not its id has been learned since. That is `isStill`'s epoch
    /// fallback (every `clear()` moves the epoch, and a re-login may be anyone), without
    /// requiring the id to be known now: a cookie handover whose `/users/me/` failed leaves
    /// it unknown, and the list should still page.
    public func ownsList(now: SignedInSession) -> Bool {
        guard let userID else { return now.epoch == epoch }
        return userID == now.userID
    }

    public init(userID: UUID?, epoch: Int) {
        self.userID = userID
        self.epoch = epoch
    }
}
