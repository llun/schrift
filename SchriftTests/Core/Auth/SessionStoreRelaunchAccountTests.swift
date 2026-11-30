import XCTest

@testable import Schrift

/// A re-login that handed over cookies but was never confirmed leaves the previous account's
/// cookies in the Keychain; the account learned meanwhile must not survive the relaunch.
final class SessionStoreRelaunchAccountTests: SessionStoreTestCase {
    private let accountA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    private let accountB = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!

    /// Signed in as A, then a web login handed over B's cookies and Home learned B before any
    /// confirmation; the app quits.
    private func unfinishedHandover(keychain: FakeKeychainStore) throws {
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: FakeCookieStorage())
        try store.signIn(serverURL: serverURL, userID: accountA)
        store.noteSessionCookiesReplaced()
        SignedInUserStore(userDefaults: userDefaults).remember(accountB)
        CurrentUserCacheStore(userDefaults: userDefaults).remember(CurrentUser(id: accountB, email: "b@example.org"))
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
}
