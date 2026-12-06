import XCTest

@testable import Schrift
@testable import SchriftCore

/// A re-login that handed over cookies but was never confirmed leaves the previous account's
/// cookies in the Keychain; the account learned meanwhile must not survive the relaunch.
final class SessionStoreRelaunchAccountTests: SessionStoreTestCase {
    private let accountA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let accountB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    private let forgetAccountAtLaunchKey = "dev.llun.Schrift.forgetAccountAtLaunch"
    private let webLoginsSinceConfirmKey = "dev.llun.Schrift.webLoginsSinceConfirm"

    /// Signed in as A, then a web login handed over B's cookies and Home learned B before any
    /// confirmation; the app quits.
    @discardableResult
    private func unfinishedHandover(
        keychain: FakeKeychainStore, storage: FakeCookieStorage = FakeCookieStorage()
    ) throws -> SessionStore {
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)
        storage.setCookie(makeCookie())
        try store.signIn(serverURL: serverURL, userID: accountA)
        store.noteSessionCookiesReplaced(
            store.noteSessionCookiesWillChange(), cookies: [], for: URL(string: "https://docs.llun.dev")!)
        SignedInUserStore(userDefaults: userDefaults).remember(accountB)
        CurrentUserCacheStore(userDefaults: userDefaults).remember(CurrentUser(id: accountB, email: "b@example.org"))
        return store
    }

    func testRelaunchAfterAnUnconfirmedHandoverForgetsTheAccount() throws {
        try unfinishedHandover(keychain: FakeKeychainStore())

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID)
        XCTAssertNil(CurrentUserCacheStore(userDefaults: userDefaults).user)
    }

    func testRelaunchWithNoUnconfirmedHandoverKeepsTheAccount() throws {
        let store = SessionStore(
            userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: FakeCookieStorage())
        try store.signIn(serverURL: serverURL, userID: accountA)

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, accountA)
    }

    func testAConfirmedSignInAfterTheRelaunchIsKeptAcrossTheNextOne() throws {
        let keychain = FakeKeychainStore()
        try unfinishedHandover(keychain: keychain)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        let relaunched = SessionStore(
            userDefaults: userDefaults, keychain: keychain, cookieStorage: FakeCookieStorage())

        try relaunched.signIn(serverURL: serverURL, userID: accountB)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, accountB)
    }

    func testForgettingTheAccountHidesItsDraftsWithoutDeletingThem() throws {
        try unfinishedHandover(keychain: FakeKeychainStore())
        let drafts = PendingDraftStore(userDefaults: userDefaults)
        let documentID = UUID()
        drafts.save(PendingDraft(documentID: documentID, title: "B's", markdown: "Unsent", updatedAt: Date()))

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertNil(drafts.draft(for: documentID), "hidden until the account is confirmed")
        XCTAssertTrue(drafts.allDraftsOfEveryAccount().contains { $0.documentID == documentID }, "never deleted")
    }

    /// Drafts the launch left without a server (another account's then) go to the server that
    /// account's next confirmed sign-in is on, and nobody else's move.
    func testAConfirmedSignInPlacesThatAccountsDraftsTheLaunchLeftWithoutAServer() throws {
        // Unbound: saves with no server, as the launch leaves another account's earlier drafts.
        let earlier = PendingDraftStore(userDefaults: userDefaults)
        let mine = UUID()
        let theirs = UUID()
        earlier.save(
            PendingDraft(documentID: mine, title: "B's", markdown: "Unsent", updatedAt: Date(), ownerUserID: accountB))
        earlier.save(
            PendingDraft(documentID: theirs, title: "A's", markdown: "Theirs", updatedAt: Date(), ownerUserID: accountA)
        )
        let store = SessionStore(
            userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: FakeCookieStorage())

        try store.signIn(serverURL: serverURL, userID: accountB)

        let onServer = PendingDraftStore(userDefaults: userDefaults, serverOrigin: "https://docs.llun.dev")
        XCTAssertEqual(onServer.draft(for: mine)?.markdown, "Unsent")
        XCTAssertNil(onServer.draft(for: theirs, owner: accountA), "another account's waits for its own sign-in")
        XCTAssertEqual(earlier.draft(for: theirs, owner: accountA)?.markdown, "Theirs", "untouched")
    }

    /// The confirmed sign-in files that account's cached bodies the launch left loose beside its
    /// drafts, under the server the sign-in is on.
    func testAConfirmedSignInFilesThatAccountsLooseCachedBodies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let documentID = UUID()
        PendingDraftStore(userDefaults: userDefaults).save(
            PendingDraft(
                documentID: documentID, title: "B's", markdown: "Unsent", updatedAt: Date(), ownerUserID: accountB))
        DocumentContentCacheStore(directory: root.appendingPathComponent(accountB.uuidString.lowercased()))
            .save(CachedDocumentContent(documentID: documentID, title: "B's", markdown: "Cached", syncedAt: Date()))
        let replicas = ReplicaStore(directory: root.appendingPathComponent("ReplicaDrafts"))
        let store = SessionStore(
            userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: FakeCookieStorage(),
            fileLooseCachedBodies: { owner, server in
                DocumentContentCacheStore(root: root, serverOrigin: server, userDefaults: self.userDefaults)
                    .fileLooseBodies(of: owner, replicaStore: replicas)
            })

        try store.signIn(serverURL: serverURL, userID: accountB)

        let onServer = DocumentContentCacheStore(
            root: root, serverOrigin: "https://docs.llun.dev", userDefaults: userDefaults)
        XCTAssertEqual(onServer.content(for: documentID)?.markdown, "Cached")
    }

    /// The forget is one-shot: a launch that already forgot must not forget again, or an offline
    /// launch stays read-only for good even though the restored cookies are valid. The launch is
    /// the forget plus the store that restores the snapshot, which consumes the flag.
    func testTheForgetIsOneShot() throws {
        let keychain = FakeKeychainStore()
        try unfinishedHandover(keychain: keychain)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: FakeCookieStorage())
        SignedInUserStore(userDefaults: userDefaults).remember(accountB)

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, accountB)
    }

    /// An earlier build recorded an unfinished handover only in the counter. The first launch of
    /// this build must still forget, then keep the account it re-learns from the restored cookies.
    func testALegacyCounterWithNoFlagForgetsOnceThenKeeps() throws {
        let keychain = FakeKeychainStore()
        try unfinishedHandover(keychain: keychain)
        userDefaults.removeObject(forKey: forgetAccountAtLaunchKey)
        XCTAssertGreaterThan(userDefaults.integer(forKey: webLoginsSinceConfirmKey), 0)

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID, "the legacy counter still forgets")

        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: FakeCookieStorage())
        SignedInUserStore(userDefaults: userDefaults).remember(accountB)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, accountB, "the next launch keeps it")
    }

    /// The clear forgets the account before the snapshot is read. A transient Keychain read
    /// failure must not consume the flag, or the next launch would pair the new account with the
    /// previous one's cookies.
    func testAFailedSnapshotReadKeepsTheFlagPending() throws {
        let keychain = FakeKeychainStore()
        try unfinishedHandover(keychain: keychain)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        keychain.failingLoadKeys = [cookiesKeychainKey]

        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: FakeCookieStorage())

        XCTAssertTrue(userDefaults.bool(forKey: forgetAccountAtLaunchKey), "the warning survives the failed read")
        SignedInUserStore(userDefaults: userDefaults).remember(accountB)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID, "the next launch still forgets")
    }

    /// A sign-in whose snapshot write failed leaves the flag set. The background refresh saving
    /// the confirmed session's cookies later must clear it, or the next launch forgets a confirmed
    /// account.
    func testABackgroundRefreshThatSavesTheCookiesClearsTheFlag() throws {
        let keychain = FakeKeychainStore()
        let storage = FakeCookieStorage()
        try unfinishedHandover(keychain: keychain, storage: storage)
        keychain.failingSaveKeys = [cookiesKeychainKey]
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)
        try store.signIn(serverURL: serverURL, userID: accountB)
        XCTAssertTrue(userDefaults.bool(forKey: forgetAccountAtLaunchKey), "the failed snapshot keeps the warning")

        keychain.failingSaveKeys = []
        storage.setCookie(makeCookie(value: "fake-rotated-session"))
        store.refreshPersistedSessionCookies()

        XCTAssertFalse(userDefaults.bool(forKey: forgetAccountAtLaunchKey), "the saved snapshot clears it")
        SignedInUserStore(userDefaults: userDefaults).remember(accountB)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, accountB)
    }

    /// The flag is raised before the cookie write, so a process death between the write and the
    /// counter bump still leaves something to trigger the forget.
    func testTheFlagAloneTriggersTheForget() throws {
        let store = SessionStore(
            userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: FakeCookieStorage())
        store.noteSessionCookiesWillChange()
        SignedInUserStore(userDefaults: userDefaults).remember(accountB)

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID)
    }

    /// A sign-in whose cookie snapshot write fails leaves A's cookies in the Keychain, so the
    /// flag must stay set and the next launch must forget B rather than pair it with them.
    func testAFailedCookieSnapshotKeepsTheFlagSoTheNextLaunchForgets() throws {
        let keychain = FakeKeychainStore()
        try unfinishedHandover(keychain: keychain)
        keychain.failingSaveKeys = [cookiesKeychainKey]
        let store = SessionStore(
            userDefaults: userDefaults, keychain: keychain, cookieStorage: FakeCookieStorage())

        try store.signIn(serverURL: serverURL, userID: accountB)
        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, accountB)

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID)
    }

    func testSignOutClearsTheFlag() throws {
        let store = try unfinishedHandover(keychain: FakeKeychainStore())

        try store.signOut()
        SignedInUserStore(userDefaults: userDefaults).remember(accountA)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)

        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, accountA)
    }

    /// The app builds its one store at launch (`SchriftApp`), after the forget, and hands it to
    /// `RootView` — whose initializer now requires one, so the compiler is what stops a view
    /// building its own. This is why: construction itself restores the Keychain snapshot, so a
    /// store built mid-session puts the previous account's cookies back over the live ones.
    func testASecondConstructionRestoresTheSnapshotOverLiveCookies() throws {
        let keychain = FakeKeychainStore()
        let storage = FakeCookieStorage()
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)
        storage.setCookie(makeCookie(value: "account-a"))
        try store.signIn(serverURL: serverURL, userID: accountA)
        storage.setCookie(makeCookie(value: "account-b"))

        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)

        XCTAssertEqual(storage.cookies(for: serverURL)?.first?.value, "account-a")
    }

    /// The launch path — forget, then build the store — restores the cookies without re-learning
    /// the account the forget just dropped.
    func testTheLaunchStoreRestoresCookiesWithoutRelearningTheForgottenAccount() throws {
        let keychain = FakeKeychainStore()
        let storage = FakeCookieStorage()
        try unfinishedHandover(keychain: keychain, storage: storage)
        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        let coldStorage = FakeCookieStorage()

        let launched = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: coldStorage)

        XCTAssertTrue(launched.isAuthenticated)
        XCTAssertEqual(coldStorage.cookies(for: serverURL)?.first?.value, "fake-session-value")
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID)
    }

    /// Abandoning a still-current switch that never wrote cookies (dismantle or timeout)
    /// restores both `forgetAccountAtLaunch` and `cookiesAwaitingConfirmation`, so an offline
    /// relaunch keeps the account and background cookie refreshes stay enabled.
    func testAbandoningACurrentSwitchRestoresPreSwitchFlags() throws {
        let keychain = FakeKeychainStore()
        let storage = FakeCookieStorage()
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)
        storage.setCookie(makeCookie(value: "fake-initial-session"))
        try store.signIn(serverURL: serverURL, userID: accountA)

        let token = store.noteSessionCookiesWillChange()
        XCTAssertTrue(userDefaults.bool(forKey: forgetAccountAtLaunchKey))

        XCTAssertTrue(store.abandonSessionCookiesChange(token))
        XCTAssertFalse(userDefaults.bool(forKey: forgetAccountAtLaunchKey))

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, accountA)

        storage.setCookie(makeCookie(value: "fake-rotated-session"))
        store.refreshPersistedSessionCookies()
        let stored = try JSONDecoder().decode(
            [StoredCookie].self, from: try XCTUnwrap(keychain.load(forKey: cookiesKeychainKey)))
        XCTAssertEqual(stored.map(\.value), ["fake-rotated-session"], "background refresh is re-enabled")
    }

    /// If an earlier unconfirmed handover already raised the flags, abandoning a later switch
    /// must restore them as set rather than clearing them.
    func testAbandoningASwitchPreservesEarlierUnconfirmedFlags() throws {
        let keychain = FakeKeychainStore()
        let storage = FakeCookieStorage()
        let store = try unfinishedHandover(keychain: keychain, storage: storage)

        let token = store.noteSessionCookiesWillChange()
        XCTAssertTrue(store.abandonSessionCookiesChange(token))

        XCTAssertTrue(userDefaults.bool(forKey: forgetAccountAtLaunchKey))
        storage.setCookie(makeCookie(value: "fake-unconfirmed-session"))
        store.refreshPersistedSessionCookies()
        let stored = try JSONDecoder().decode(
            [StoredCookie].self, from: try XCTUnwrap(keychain.load(forKey: cookiesKeychainKey)))
        XCTAssertEqual(stored.map(\.value), ["fake-session-value"], "unconfirmed cookies stay out of Keychain")

        SessionStore.forgetAccountAfterUnconfirmedHandover(userDefaults: userDefaults)
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID)
    }

    /// Abandoning a superseded switch leaves the flags raised until the superseding switch ends.
    func testAbandoningASupersededSwitchDoesNotClearFlags() throws {
        let keychain = FakeKeychainStore()
        let storage = FakeCookieStorage()
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)
        storage.setCookie(makeCookie(value: "fake-initial-session"))
        try store.signIn(serverURL: serverURL, userID: accountA)

        let first = store.noteSessionCookiesWillChange()
        let second = store.noteSessionCookiesWillChange()

        XCTAssertFalse(store.abandonSessionCookiesChange(first))
        XCTAssertTrue(userDefaults.bool(forKey: forgetAccountAtLaunchKey))

        XCTAssertTrue(store.abandonSessionCookiesChange(second))
        XCTAssertFalse(userDefaults.bool(forKey: forgetAccountAtLaunchKey))
    }
}
