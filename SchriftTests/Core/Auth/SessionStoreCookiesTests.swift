import XCTest

@testable import Schrift
@testable import SchriftCore

// Cookie fixtures use obviously fake values; no test prints cookie values.
@MainActor
final class SessionStoreCookiesTests: SessionStoreTestCase {
    func testSignInSnapshotsServerCookiesIntoKeychain() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie())
        cookieStorage.setCookie(makeCookie(name: "csrftoken", value: "fake-csrf-value"))
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)

        try store.signIn(serverURL: serverURL)

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(Set(stored.map(\.name)), Set(["docs_sessionid", "csrftoken"]))
    }

    func testSignInSnapshotsOnlyServerCookiesNotIdPCookies() throws {
        // The snapshot must stay scoped to the chosen server: an IdP-host
        // cookie that happens to sit in the shared storage is a third-party
        // credential and must never enter the Keychain. A regression to
        // "persist all cookies" would leak it and pass every other test.
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie())
        cookieStorage.setCookie(makeIdPCookie())
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)

        try store.signIn(serverURL: serverURL)

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(stored.map(\.name), ["docs_sessionid"])
        XCTAssertFalse(stored.contains { $0.domain.contains("idp.example.org") })
    }

    func testSignOutDeletesServerAndIdPCookies() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie())
        cookieStorage.setCookie(makeIdPCookie())
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)

        try store.signOut()

        // The IdP's cookie goes too: an intentional sign-out ends its single sign-on.
        XCTAssertEqual(cookieStorage.storedCookies.map(\.name), [])
    }

    func testInitRestoresPersistedCookiesWhenAuthenticated() throws {
        let keychain = FakeKeychainStore()
        let firstStorage = FakeCookieStorage()
        firstStorage.setCookie(makeCookie())
        let first = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: firstStorage)
        try first.signIn(serverURL: serverURL)

        // A fresh launch after process death: the cookie storage starts empty.
        let secondStorage = FakeCookieStorage()
        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: secondStorage)

        XCTAssertEqual(secondStorage.storedCookies.map(\.name), ["docs_sessionid"])
        XCTAssertEqual(secondStorage.storedCookies.first?.value, "fake-session-value")
    }

    /// The two cookies Django actually sets, with the attributes it actually sets them with.
    /// `restoreSessionCookies` rebuilds each through `HTTPCookie(properties:)` and
    /// `compactMap`s the result — a cookie that fails to reconstruct vanishes silently. If
    /// `csrftoken` were the one to vanish, reads would keep working (the session cookie
    /// survives) while every non-GET request 403s with no token attached, which is exactly
    /// the shape of the create-document bug.
    func testRestoreKeepsBothTheSessionCookieAndTheRealisticCSRFCookie() throws {
        let keychain = FakeKeychainStore()
        let firstStorage = FakeCookieStorage()
        // Session-only, HttpOnly, Secure, SameSite=Lax.
        firstStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "sessionid", .value: "fake-session-value",
                .secure: "TRUE", HTTPCookiePropertyKey("HttpOnly"): "TRUE",
                .sameSitePolicy: HTTPCookieStringPolicy.sameSiteLax.rawValue,
            ])!)
        // One-year expiry, Secure, readable by JS (not HttpOnly), SameSite=Lax.
        firstStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "csrftoken", .value: "fake-csrf-value",
                .secure: "TRUE", .expires: Date().addingTimeInterval(31_449_600),
                .sameSitePolicy: HTTPCookieStringPolicy.sameSiteLax.rawValue,
            ])!)
        let first = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: firstStorage)
        try first.signIn(serverURL: serverURL)

        // A fresh launch after process death: the cookie storage starts empty.
        let secondStorage = FakeCookieStorage()
        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: secondStorage)

        let restored = Set(secondStorage.storedCookies.map(\.name))
        XCTAssertTrue(restored.contains("sessionid"), "session cookie lost on restore")
        XCTAssertTrue(restored.contains("csrftoken"), "CSRF cookie lost on restore — every write would 403")
    }

    /// `csrfToken(from:host:)` is what `performRequest` calls to build the `X-CSRFToken` header,
    /// and it reads the restored jar. Pin the whole chain, not just the cookie names.
    func testRestoredCookiesStillYieldACSRFTokenForTheRequestHeader() throws {
        let keychain = FakeKeychainStore()
        let firstStorage = FakeCookieStorage()
        firstStorage.setCookie(makeCookie())
        firstStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "csrftoken", .value: "fake-csrf-value",
                .secure: "TRUE", .expires: Date().addingTimeInterval(31_449_600),
                .sameSitePolicy: HTTPCookieStringPolicy.sameSiteLax.rawValue,
            ])!)
        let first = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: firstStorage)
        try first.signIn(serverURL: serverURL)

        let secondStorage = FakeCookieStorage()
        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: secondStorage)

        let cookies = try XCTUnwrap(secondStorage.cookies(for: serverURL))
        XCTAssertEqual(csrfToken(from: cookies, host: "docs.llun.dev"), "fake-csrf-value")
    }

    /// Django gives `csrftoken` a one-year expiry. If that expiry has passed — or the device
    /// clock runs ahead of it — `validStoredCookies` drops it and every write silently loses
    /// its token, while the session-only `sessionid` sails through and reads keep working.
    func testAnExpiredCSRFCookieIsDroppedWhileTheSessionCookieSurvives() {
        let sessionOnly = StoredCookie(makeCookie())
        let expiredCSRF = StoredCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "csrftoken", .value: "fake-csrf-value",
                .expires: Date().addingTimeInterval(-60),
            ])!)

        let valid = validStoredCookies([sessionOnly, expiredCSRF])

        XCTAssertEqual(valid.map(\.name), ["docs_sessionid"])
    }

    func testInitDoesNotRestoreCookiesWhenUnauthenticated() throws {
        let keychain = FakeKeychainStore()
        let cookies = [StoredCookie(makeCookie())]
        try keychain.save(JSONEncoder().encode(cookies), forKey: cookiesKeychainKey)

        let storage = FakeCookieStorage()
        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)

        XCTAssertTrue(storage.storedCookies.isEmpty)
    }

    func testInitToleratesCorruptedCookieDataInKeychain() throws {
        let keychain = FakeKeychainStore()
        try keychain.save(Data([1]), forKey: "dev.llun.Schrift.isAuthenticated")
        try keychain.save(Data("not json".utf8), forKey: cookiesKeychainKey)

        let storage = FakeCookieStorage()
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)

        XCTAssertTrue(store.isAuthenticated)
        XCTAssertTrue(storage.storedCookies.isEmpty)
    }

    func testSignOutDeletesKeychainCookiesAndServerCookies() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie())
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)

        try store.signOut()

        XCTAssertNil(try keychain.load(forKey: cookiesKeychainKey))
        XCTAssertTrue(cookieStorage.storedCookies.isEmpty)
    }

    // MARK: - Refreshing the snapshot

    /// The server rotates or extends its cookies during a session; a snapshot taken only at
    /// sign-in restored the stale ones at the next launch and its first request 401'd.
    func testRefreshPersistsCookiesTheServerChangedSinceSignIn() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie(value: "fake-sign-in-session"))
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)
        cookieStorage.setCookie(makeCookie(value: "fake-rotated-session"))

        store.refreshPersistedSessionCookies()

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(stored.map(\.value), ["fake-rotated-session"])
    }

    func testRefreshWritesNothingWhenTheCookiesAreUnchanged() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie())
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)
        let savesAfterSignIn = keychain.saveCounts[cookiesKeychainKey]

        store.refreshPersistedSessionCookies()

        XCTAssertEqual(keychain.saveCounts[cookiesKeychainKey], savesAfterSignIn)
    }

    /// While a re-login is pending the cookies on hand are the ones the server refused — or
    /// another account's, between a web login's cookie handover and its confirmation.
    func testRefreshIsSkippedWhileReauthenticationIsPending() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie(value: "fake-sign-in-session"))
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)
        store.noteSessionExpired()
        cookieStorage.setCookie(makeCookie(value: "fake-unconfirmed-session"))

        store.refreshPersistedSessionCookies()

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(stored.map(\.value), ["fake-sign-in-session"])
    }

    func testRefreshNeverReplacesTheSnapshotWithNothing() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        let cookie = makeCookie()
        cookieStorage.setCookie(cookie)
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)
        cookieStorage.deleteCookie(cookie)

        store.refreshPersistedSessionCookies()

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(stored.map(\.name), ["docs_sessionid"])
    }

    func testRefreshDoesNothingWhenSignedOut() {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie())
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)

        store.refreshPersistedSessionCookies()

        XCTAssertNil(try keychain.load(forKey: cookiesKeychainKey))
    }

    /// A web login whose confirmation failed leaves possibly another account's cookies live,
    /// and dismissing the sheet then clears `needsReauthentication` — the refresh must still
    /// leave them out of the Keychain, which only `signIn` may write them to.
    func testRefreshSkipsUnconfirmedCookiesEvenAfterTheSheetIsDismissed() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie(value: "fake-sign-in-session"))
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)
        store.noteSessionExpired()
        cookieStorage.setCookie(makeCookie(value: "fake-unconfirmed-session"))
        store.noteSessionCookiesReplaced(
            store.noteSessionCookiesWillChange(), cookies: [], for: URL(string: "https://docs.llun.dev")!)
        store.cancelReauthentication()

        store.refreshPersistedSessionCookies()

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(stored.map(\.value), ["fake-sign-in-session"])
    }

    /// A cancelled sheet's pending cookie copy: between the web view's write and the handover
    /// note, a background transition must not persist cookies that may be another account's —
    /// nor clear the launch-forget flag that protects them.
    func testRefreshSkipsCookiesBetweenTheWebLoginsWriteAndItsHandover() throws {
        let forgetAccountAtLaunchKey = "dev.llun.Schrift.forgetAccountAtLaunch"
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie(value: "fake-sign-in-session"))
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)
        store.noteSessionCookiesWillChange()
        cookieStorage.setCookie(makeCookie(value: "fake-unconfirmed-session"))

        store.refreshPersistedSessionCookies()

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(stored.map(\.value), ["fake-sign-in-session"])
        XCTAssertTrue(userDefaults.bool(forKey: forgetAccountAtLaunchKey), "the unconfirmed cookies stay protected")
    }

    /// The confirming `signIn` must re-enable the refresh, or the snapshot would freeze again
    /// and every cold launch would go back to logging in.
    func testSigningInAfterAHandoverReenablesTheRefresh() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeCookie(value: "fake-sign-in-session"))
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        try store.signIn(serverURL: serverURL)
        store.noteSessionExpired()
        store.noteSessionCookiesReplaced(
            store.noteSessionCookiesWillChange(), cookies: [], for: URL(string: "https://docs.llun.dev")!)
        try store.signIn(serverURL: serverURL)
        cookieStorage.setCookie(makeCookie(value: "fake-rotated-session"))

        store.refreshPersistedSessionCookies()

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(stored.map(\.value), ["fake-rotated-session"])
    }

    /// A confirmation's cookies go in with `setCookies(_:for:)`, so one for another domain (a
    /// hostile `Domain=` on the server's answer) never reaches the shared store, while one
    /// scoped to `/api/` does. A real store, so Foundation's own domain rule is the one tested.
    func testConfirmationCookiesForAnotherDomainAreNotInstalled() throws {
        let cookieStorage = try XCTUnwrap(URLSessionConfiguration.ephemeral.httpCookieStorage)
        let store = SessionStore(
            userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: cookieStorage)
        let apiScoped = try XCTUnwrap(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/api/", .name: "csrftoken", .value: "fake-csrf-value",
            ]))

        store.installConfirmationCookies(
            [
                makeCookie(value: "fake-rotated-session"), apiScoped,
                makeIdPCookie(name: "planted", value: "fake-foreign-value"),
            ],
            replacing: [], for: serverURL)

        XCTAssertEqual(
            Set((cookieStorage.cookies ?? []).map(\.value)), ["fake-rotated-session", "fake-csrf-value"])
    }

    private func makeDomainCookie(_ name: String, _ value: String, domain: String, path: String = "/") -> HTTPCookie {
        HTTPCookie(properties: [.domain: domain, .path: path, .name: name, .value: value])!
    }

    /// The Keychain snapshot follows the handover's rule: a sibling app's parent-domain
    /// `csrftoken` the server's own shadows stays out, a lone parent-domain session cookie (the
    /// server's `SESSION_COOKIE_DOMAIN`) goes in.
    func testSignInSnapshotDropsAShadowedParentDomainCookieButKeepsALoneOne() throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        cookieStorage.setCookie(makeDomainCookie("csrftoken", "fake-sibling-csrf", domain: ".llun.dev"))
        cookieStorage.setCookie(makeDomainCookie("sessionid", "fake-parent-session", domain: ".llun.dev"))
        cookieStorage.setCookie(makeCookie(name: "csrftoken", value: "fake-csrf-value"))
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)

        try store.signIn(serverURL: serverURL)

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(Set(stored.map(\.value)), ["fake-parent-session", "fake-csrf-value"])
    }

    /// A snapshot saved before the handover filter may hold the IdP's, a sibling's and a shadowing
    /// parent-domain cookie: the launch restore puts back only the server's.
    func testLaunchRestoresOnlyTheServersCookiesFromAnOlderSnapshot() throws {
        let keychain = FakeKeychainStore()
        let first = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: FakeCookieStorage())
        try first.signIn(serverURL: serverURL)
        let snapshot = [
            makeIdPCookie(), makeDomainCookie("sso", "fake-sibling", domain: "sso.llun.dev"),
            makeDomainCookie("csrftoken", "fake-sibling-csrf", domain: ".llun.dev"),
            makeDomainCookie("sessionid", "fake-parent-session", domain: ".llun.dev"),
            makeCookie(name: "csrftoken", value: "fake-csrf-value"),
        ].map(StoredCookie.init)
        try keychain.save(try JSONEncoder().encode(snapshot), forKey: cookiesKeychainKey)

        let restored = FakeCookieStorage()
        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: restored)

        XCTAssertEqual(Set(restored.storedCookies.map(\.value)), ["fake-parent-session", "fake-csrf-value"])
    }

    /// The handover seeding the confirmation and the confirmation's own cookies both drop a
    /// parent-domain cookie that the server's host cookie of the same name shadows.
    func testHandoverAndConfirmationDropAShadowedParentDomainCookie() throws {
        let cookieStorage = FakeCookieStorage()
        let store = SessionStore(
            userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: cookieStorage)
        cookieStorage.setCookie(makeDomainCookie("csrftoken", "fake-sibling-csrf", domain: ".llun.dev"))
        cookieStorage.setCookie(makeCookie(name: "csrftoken", value: "fake-csrf-value"))

        XCTAssertEqual(store.sessionCookies(for: serverURL).map(\.value), ["fake-csrf-value"])

        let installed = FakeCookieStorage()
        let installing = SessionStore(
            userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: installed)
        installing.installConfirmationCookies(
            [
                makeDomainCookie("sessionid", "fake-sibling-session", domain: ".llun.dev"),
                makeCookie(name: "sessionid", value: "fake-rotated-session"),
            ],
            replacing: [], for: serverURL)
        XCTAssertEqual(installed.storedCookies.map(\.value), ["fake-rotated-session"])
    }

    /// The launch prunes what older builds (which copied every WebKit cookie) or an unconfirmed
    /// login to another host left in the jar: the IdP's, a sibling host's and a parent-domain
    /// `csrftoken` the server's own shadows go; the server's and a lone parent-domain `sessionid`
    /// stay. A launch with no snapshot to restore prunes too.
    func testLaunchPrunesTheJarToTheServersCookies() throws {
        let keychain = FakeKeychainStore()
        let first = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: FakeCookieStorage())
        try first.signIn(serverURL: serverURL)
        try keychain.delete(forKey: cookiesKeychainKey)
        let jar = FakeCookieStorage()
        jar.setCookie(makeIdPCookie())
        jar.setCookie(makeDomainCookie("sso", "fake-sibling", domain: "sso.llun.dev"))
        jar.setCookie(makeDomainCookie("csrftoken", "fake-sibling-csrf", domain: ".llun.dev"))
        jar.setCookie(makeDomainCookie("sessionid", "fake-parent-session", domain: ".llun.dev"))
        jar.setCookie(makeCookie(name: "csrftoken", value: "fake-csrf-value"))

        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: jar)

        XCTAssertEqual(Set(jar.storedCookies.map(\.value)), ["fake-parent-session", "fake-csrf-value"])
    }

    /// With no server address on record there is no server to restore cookies for.
    func testLaunchWithoutAStoredServerRestoresNothing() throws {
        let keychain = FakeKeychainStore()
        try keychain.save(Data([1]), forKey: "dev.llun.Schrift.isAuthenticated")
        try keychain.save(JSONEncoder().encode([StoredCookie(makeCookie())]), forKey: cookiesKeychainKey)
        let storage = FakeCookieStorage()

        _ = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: storage)

        XCTAssertTrue(storage.storedCookies.isEmpty)
    }

    /// The confirmation's install deletes, from the shared jar, a parent-domain handover cookie the
    /// server's own shadows, and prunes what else is there that is not the server's.
    func testConfirmationInstallDeletesAShadowedParentDomainCookieAndPrunesTheJar() {
        let jar = FakeCookieStorage()
        let store = SessionStore(userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: jar)
        let sibling = makeDomainCookie("csrftoken", "fake-sibling-csrf", domain: ".llun.dev")
        let own = makeCookie(name: "csrftoken", value: "fake-csrf-value")
        jar.setCookie(sibling)
        jar.setCookie(own)
        jar.setCookie(makeIdPCookie())

        store.installConfirmationCookies(
            [sibling, own, makeCookie(value: "fake-rotated-session")], replacing: [sibling, own], for: serverURL)

        XCTAssertEqual(Set(jar.storedCookies.map(\.value)), ["fake-csrf-value", "fake-rotated-session"])
    }

    /// The snapshot takes the server's cookies on every path: an `/api/`-scoped `csrftoken` is
    /// kept, and the parent-domain one it shadows stays out even though only it applies at "/".
    func testSnapshotKeepsAnAPIScopedCookieAndDropsTheParentOneItShadows() throws {
        let keychain = FakeKeychainStore()
        let jar = FakeCookieStorage()
        jar.setCookie(makeCookie())
        jar.setCookie(makeDomainCookie("csrftoken", "fake-sibling-csrf", domain: ".llun.dev"))
        jar.setCookie(makeDomainCookie("csrftoken", "fake-csrf-value", domain: "docs.llun.dev", path: "/api/"))
        let store = SessionStore(userDefaults: userDefaults, keychain: keychain, cookieStorage: jar)

        try store.signIn(serverURL: serverURL)

        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(Set(stored.map(\.value)), ["fake-session-value", "fake-csrf-value"])
    }
}
