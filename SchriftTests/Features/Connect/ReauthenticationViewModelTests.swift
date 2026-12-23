import XCTest

@testable import Schrift
@testable import SchriftCore

/// Records the `Cookie` header a stub handler saw, off the main actor.
private final class CookieHeaderBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: String?

    func record(_ request: URLRequest) {
        lock.lock()
        defer { lock.unlock() }
        value = request.value(forHTTPHeaderField: "Cookie")
    }

    var cookie: String? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

// Cookie fixtures use obviously fake values; no test prints cookie values.
@MainActor
final class ReauthenticationViewModelTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private let suiteName = "dev.llun.Schrift.tests.ReauthenticationViewModelTests"
    private let serverURL = URL(string: "https://docs.llun.dev")!
    private let cookiesKeychainKey = "dev.llun.Schrift.sessionCookies"

    override func setUp() async throws {
        try await super.setUp()
        userDefaults = UserDefaults(suiteName: suiteName)
        userDefaults.removePersistentDomain(forName: suiteName)
        MockURLProtocol.reset()
    }

    override func tearDown() async throws {
        userDefaults.removePersistentDomain(forName: suiteName)
        MockURLProtocol.reset()
        try await super.tearDown()
    }

    private func makeViewModel(
        keychain: FakeKeychainStore = FakeKeychainStore(),
        cookieStorage: FakeCookieStorage = FakeCookieStorage(),
        clearWebSiteData: @escaping (_ includingCookies: Bool) -> Void = { _ in },
        stub: @escaping @Sendable (URLRequest) -> MockURLProtocol.Stub
    ) throws -> ReauthenticationViewModel {
        MockURLProtocol.stubHandler = stub
        let sessionStore = SessionStore(
            userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage,
            clearWebSiteData: clearWebSiteData)
        // Reauthentication starts from a signed-in session whose server-side
        // half has died: sign in, then mark the session expired.
        try sessionStore.signIn(serverURL: serverURL)
        sessionStore.noteSessionExpired()
        return ReauthenticationViewModel(
            serverURL: serverURL,
            sessionStore: sessionStore,
            apiClientFactory: { serverURL, cookies in
                DocsAPIClient.confirmation(
                    serverURL: serverURL, cookies: cookies,
                    configuration: MockURLProtocol.routing(DocsAPIClient.confirmationConfiguration()))
            }
        )
    }

    /// What a login web view captures: the server's session cookie.
    private func sessionCookie(_ value: String) throws -> HTTPCookie {
        try XCTUnwrap(
            HTTPCookie(properties: [.domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: value]))
    }

    func testHandleLoginCompleteSuccessClearsFlagAndRepersistsCookies() async throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        let viewModel = try makeViewModel(keychain: keychain, cookieStorage: cookieStorage) { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }
        // The re-login web view just synced a fresh cookie into the storage.
        cookieStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-fresh-session",
            ])!)

        await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.sessionStore.needsReauthentication)
        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        let data = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey))
        let stored = try JSONDecoder().decode([StoredCookie].self, from: data)
        XCTAssertEqual(stored.map(\.name), ["docs_sessionid"])
        XCTAssertEqual(stored.first?.value, "fake-fresh-session")
    }

    // MARK: - The sign-in page's own states

    /// A page that cannot load never reaches the signed-in app, so the sheet says so and offers
    /// the same start URL again — unlike the first sign-in, there is no Connect screen behind it
    /// to sign in from.
    func testAFailedPageLoadShowsTheErrorAndTryAgainLoadsItAgain() throws {
        let viewModel = try makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }

        viewModel.loginDidProgress(.navigating)
        XCTAssertTrue(viewModel.isLoadingLoginPage)
        XCTAssertNil(viewModel.errorKey)

        viewModel.loginDidProgress(.failed)
        XCTAssertFalse(viewModel.isLoadingLoginPage)
        XCTAssertEqual(viewModel.errorKey, .connect_error_login_page_failed)
        XCTAssertTrue(viewModel.canRetryLoginPage)

        viewModel.retryLoginPage()
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.isLoadingLoginPage)
        XCTAssertEqual(viewModel.loadAttempt, 1, "a fresh web view loads the same start URL again")
    }

    /// A page that came to rest is not loading and has nothing to retry.
    func testAStoppedPageOffersNoRetry() throws {
        let viewModel = try makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }

        viewModel.loginDidProgress(.navigating)
        viewModel.loginDidProgress(.stopped)
        XCTAssertFalse(viewModel.isLoadingLoginPage)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.canRetryLoginPage)
    }

    /// The web view that signed in reports only once, so after a failed confirmation nothing but a
    /// fresh one can finish the login.
    func testAFailedConfirmationOffersAFreshLogin() async throws {
        let viewModel = try makeViewModel { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }

        await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])
        XCTAssertTrue(viewModel.canRetryLoginPage)

        viewModel.retryLoginPage()
        XCTAssertEqual(viewModel.loadAttempt, 1)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.canRetryLoginPage)
    }

    /// A sheet a cancel or a newer attempt has replaced reports nothing: its page is not this
    /// session's to show.
    func testACancelledSheetsPageProgressChangesNothing() throws {
        let viewModel = try makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.sessionStore.cancelReauthentication()

        viewModel.loginDidProgress(.failed)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.isLoadingLoginPage)

        viewModel.retryLoginPage()
        XCTAssertEqual(viewModel.loadAttempt, 0)
    }

    func testHandleLoginCompleteFailureShowsErrorAndKeepsFlag() async throws {
        let viewModel = try makeViewModel { _ in .init(statusCode: 401, headers: [:], body: Data(), error: nil) }

        await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertEqual(viewModel.errorKey, .reauth_error_sign_in_failed)
        XCTAssertTrue(viewModel.sessionStore.needsReauthentication)
        XCTAssertFalse(viewModel.isConfirming)
    }

    /// The sheet can be answered by a **different** account, and by the time it reports back
    /// that account's cookies are already live in the shared storage — `WebLoginView` syncs
    /// them before it calls anything. `signIn`, which is what forgets the previous account,
    /// runs only if the confirming `/users/me/` succeeds; so a 5xx or a dropped connection on
    /// that one request used to leave B's session running under A's identity, with A's
    /// unsynced documents listed to B and everything B created stamped with A. Nothing
    /// re-raises the sheet afterwards, because B's session is perfectly valid.
    func testAFailedConfirmationStillForgetsTheAccountTheCookiesNoLongerBelongTo() async throws {
        let viewModel = try makeViewModel { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let signedIn = SignedInUserStore(userDefaults: userDefaults)
        let cache = CurrentUserCacheStore(userDefaults: userDefaults)
        let previousUser = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        signedIn.remember(previousUser)
        cache.remember(CurrentUser(id: previousUser, email: "ada@example.org"))

        await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertEqual(viewModel.errorKey, .reauth_error_sign_in_failed)
        XCTAssertNil(signedIn.userID, "nothing local may be listed or replayed under an account we cannot name")
        XCTAssertNil(cache.user, "and the previous account's profile must not be displayed inside the new session")
    }

    /// The same `catch` as the 500 above — `handleLoginComplete` does not branch on the error
    /// kind, so this buys no mutation-resistance the previous test lacks and is kept only
    /// because it is the shape the fix is really about: a dropped connection leaves a *valid*
    /// session behind, so unlike a 401 nothing will ever re-present the sheet to correct the
    /// identity. Read it as documentation of the motivating case, not as extra coverage.
    func testATransportFailureOnTheConfirmationAlsoForgetsTheAccount() async throws {
        let viewModel = try makeViewModel { _ in
            .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.networkConnectionLost))
        }
        let signedIn = SignedInUserStore(userDefaults: userDefaults)
        signedIn.remember(UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)

        await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertEqual(viewModel.errorKey, .reauth_error_sign_in_failed)
        XCTAssertNil(signedIn.userID)
    }

    /// The id is known by the time `signInGeneration` moves, so an editor reopening on that
    /// bump finds its replica's owner; the same account re-authenticating keeps its id.
    func testHandleLoginCompleteRemembersTheConfirmedAccount() async throws {
        let account = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let viewModel = try makeViewModel { _ in
            .init(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(account.uuidString)"}"#.utf8), error: nil)
        }
        let signedIn = SignedInUserStore(userDefaults: userDefaults)
        signedIn.remember(account)
        let generation = viewModel.sessionStore.signInGeneration

        await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertNil(viewModel.errorKey)
        XCTAssertGreaterThan(viewModel.sessionStore.signInGeneration, generation)
        XCTAssertEqual(signedIn.userID, account)
    }

    func testAnUnparseableIdentitySignsInWithTheIdentityUnknown() async throws {
        let viewModel = try makeViewModel { _ in
            .init(statusCode: 200, headers: [:], body: Data(#"{"id":42}"#.utf8), error: nil)
        }

        await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.sessionStore.needsReauthentication)
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID)
    }

    /// A sign-out while a silent re-login's `/users/me/` is on the wire wins, whether that
    /// confirmation then succeeds or fails: no sign-in after it, and no error either.
    func testASignOutDuringTheConfirmationIsNotUndone() async throws {
        for status in [200, 500] {
            let gate = MockURLProtocol.ResponseGate()
            let viewModel = try makeViewModel { _ in
                .init(statusCode: status, headers: [:], body: Data("{}".utf8), error: nil, releasedBy: gate)
            }

            let login = Task { await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: []) }
            await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
            try viewModel.sessionStore.signOut()
            gate.open()
            let signedIn = await login.value

            XCTAssertFalse(signedIn, "\(status)")
            XCTAssertNil(viewModel.errorKey, "\(status): nothing failed; the login was superseded")
            XCTAssertFalse(viewModel.sessionStore.isAuthenticated, "\(status)")
            XCTAssertFalse(viewModel.isConfirming, "\(status)")
            MockURLProtocol.reset()
        }
    }

    /// RootView's sign-out drains saves before it calls `signOut`; a re-login completing in
    /// that window would move `signInGeneration` and make RootView drop the sign-out.
    func testNoReLoginCompletesWhileASignOutIsDraining() async throws {
        let viewModel = try makeViewModel { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }
        let signedInUser = SignedInUserStore(userDefaults: userDefaults)
        signedInUser.remember(UUID(uuidString: "11111111-1111-4111-8111-111111111111")!)
        let generation = viewModel.sessionStore.signInGeneration
        let token = viewModel.cookiesWillChange()
        viewModel.sessionStore.beginSignOut()

        let signedIn = await viewModel.handleLoginComplete(token: token, cookies: [])

        XCTAssertFalse(signedIn)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.sessionStore.signInGeneration, generation, "RootView's sign-out guard still holds")
        XCTAssertNil(signedInUser.userID, "the written cookies may be another account's")
    }

    /// A re-login whose cookie capture lands after a sign-out writes no cookies and never wipes
    /// a later ConnectView sign-in's shared cookies or WebKit site data.
    func testALoginLandingAfterTheSignOutWritesNothingAndPreservesALaterSignIn() async throws {
        var clears: [Bool] = []
        let cookieStorage = FakeCookieStorage()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage, clearWebSiteData: { clears.append($0) }) { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }
        let token = viewModel.cookiesWillChange()
        try viewModel.sessionStore.signOut()
        clears = []
        // A later ConnectView sign-in already handed over its cookies.
        let connectToken = viewModel.sessionStore.noteSessionCookiesWillChange()
        viewModel.sessionStore.noteSessionCookiesReplaced(
            connectToken, cookies: [try sessionCookie("fake-connect-session")], for: viewModel.serverURL)

        let signedIn = await viewModel.handleLoginComplete(
            token: token, cookies: [try sessionCookie("fake-late-session")])

        XCTAssertFalse(signedIn)
        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertEqual(clears, [], "a superseded token must not wipe WebKit site data")
        XCTAssertEqual(
            cookieStorage.cookies(for: serverURL)?.map(\.value), ["fake-connect-session"],
            "the late re-login writes nothing and preserves the later sign-in's cookies")
    }

    /// Signing out while a confirmation is on the wire must not wipe a later ConnectView
    /// sign-in's cookies or WebKit site data when the stale confirmation returns.
    func testASignOutDuringConfirmationDoesNotWipeALaterSignInsCookies() async throws {
        var clears: [Bool] = []
        let cookieStorage = FakeCookieStorage()
        let gate = MockURLProtocol.ResponseGate()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage, clearWebSiteData: { clears.append($0) }) { _ in
            .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil, releasedBy: gate)
        }

        let oldCookie = try sessionCookie("fake-old-session")
        let login = Task {
            await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [oldCookie])
        }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        try viewModel.sessionStore.signOut()
        clears = []
        let connectToken = viewModel.sessionStore.noteSessionCookiesWillChange()
        viewModel.sessionStore.noteSessionCookiesReplaced(
            connectToken, cookies: [try sessionCookie("fake-connect-session")], for: viewModel.serverURL)
        gate.open()
        let signedIn = await login.value

        XCTAssertFalse(signedIn)
        XCTAssertEqual(clears, [])
        XCTAssertEqual(cookieStorage.cookies(for: serverURL)?.map(\.value), ["fake-connect-session"])
    }

    /// A second login's web view writes its cookies while this confirmation is still on the
    /// wire. `noteSessionCookiesWillChange` moves the clock but not `signInGeneration`, so the
    /// generation check alone let the earlier confirmation sign in — snapshotting the *new*
    /// login's live cookies under the *earlier* account and clearing the relaunch flag.
    func testALaterLoginsCookieWriteStopsAnEarlierConfirmationFromSigningIn() async throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        let gate = MockURLProtocol.ResponseGate()
        let account = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let viewModel = try makeViewModel(keychain: keychain, cookieStorage: cookieStorage) { _ in
            .init(
                statusCode: 200, headers: [:],
                body: Data(#"{"id":"\#(account.uuidString)"}"#.utf8), error: nil, releasedBy: gate)
        }
        // The first login's fresh cookie is live in the shared storage.
        cookieStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-first-session",
            ])!)

        let login = Task { await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: []) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        // A second login's web view writes its cookies before its own completion runs.
        viewModel.sessionStore.noteSessionCookiesWillChange()
        gate.open()
        let signedIn = await login.value

        XCTAssertFalse(signedIn)
        XCTAssertNil(viewModel.errorKey, "superseded, not failed")
        XCTAssertFalse(viewModel.isConfirming)
        let stored = try JSONDecoder().decode(
            [StoredCookie].self, from: try XCTUnwrap(keychain.load(forKey: cookiesKeychainKey)))
        XCTAssertTrue(stored.isEmpty, "the new login's cookies must not be snapshotted")
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID, "nor its account remembered")
    }

    /// Two logins overlap: L1 announces its cookie write, L2 announces its own, then L1's
    /// handover is noted. Ending L1's switch must not end L2's, or L1's confirmation would pass
    /// its clock check and sign in L1's id with L2's cookies. Overtaken already, L1 sends nothing.
    func testASecondLoginsAnnouncedSwitchSurvivesTheFirstLoginsHandover() async throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        let log = RequestRecorder()
        let account = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let viewModel = try makeViewModel(keychain: keychain, cookieStorage: cookieStorage) { request in
            log.record(request)
            return .init(
                statusCode: 200, headers: [:],
                body: Data(#"{"id":"\#(account.uuidString)"}"#.utf8), error: nil)
        }
        cookieStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-first-session",
            ])!)

        // L1's web view announces its write; L2's announces its own before L1's handover is noted.
        let l1 = viewModel.cookiesWillChange()
        viewModel.sessionStore.noteSessionCookiesWillChange()
        let signedIn = await viewModel.handleLoginComplete(token: l1, cookies: [])

        XCTAssertFalse(signedIn)
        XCTAssertTrue(log.methods.isEmpty, "an overtaken handover sends nothing")
        XCTAssertNil(viewModel.errorKey, "superseded, not failed")
        let stored = try JSONDecoder().decode(
            [StoredCookie].self, from: try XCTUnwrap(keychain.load(forKey: cookiesKeychainKey)))
        XCTAssertTrue(stored.isEmpty, "the later login's cookies must not be snapshotted")
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID, "nor its account remembered")
    }

    /// Two logins overlap and the later one hands over and confirms first. The earlier login's
    /// cookie capture landing afterwards must change nothing: no cookie write over the later
    /// session, no forgotten account, no generation bump, no confirmation.
    func testALateCaptureFromASupersededLoginLeavesTheLaterLoginSignedIn() async throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        let log = RequestRecorder()
        let account = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let viewModel = try makeViewModel(keychain: keychain, cookieStorage: cookieStorage) { request in
            log.record(request)
            return .init(
                statusCode: 200, headers: [:], body: Data(#"{"id":"\#(account.uuidString)"}"#.utf8), error: nil)
        }
        let first = viewModel.cookiesWillChange()
        let second = viewModel.cookiesWillChange()

        let secondSignedIn = await viewModel.handleLoginComplete(
            token: second, cookies: [try sessionCookie("fake-second-session")])
        XCTAssertTrue(secondSignedIn)
        let generation = viewModel.sessionStore.signInGeneration

        let firstSignedIn = await viewModel.handleLoginComplete(
            token: first, cookies: [try sessionCookie("fake-first-session")])

        XCTAssertFalse(firstSignedIn)
        XCTAssertNil(viewModel.errorKey, "superseded, not failed")
        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertEqual(log.methods.count, 1, "only the later login confirmed")
        XCTAssertEqual(viewModel.sessionStore.signInGeneration, generation)
        XCTAssertEqual(SignedInUserStore(userDefaults: userDefaults).userID, account)
        XCTAssertEqual(cookieStorage.storedCookies.map(\.value), ["fake-second-session"])
        let stored = try JSONDecoder().decode(
            [StoredCookie].self, from: try XCTUnwrap(keychain.load(forKey: cookiesKeychainKey)))
        XCTAssertEqual(stored.map(\.value), ["fake-second-session"])
    }

    /// A cookie capture that never answered releases the clock and fails like a confirmation,
    /// which is also what makes a silent re-login escalate to the sheet.
    func testACaptureThatTimedOutReleasesTheClockAndReportsSignInFailed() async throws {
        let log = RequestRecorder()
        let viewModel = try makeViewModel { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }

        let signedIn = await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: nil)

        XCTAssertFalse(signedIn)
        XCTAssertEqual(viewModel.errorKey, .reauth_error_sign_in_failed)
        XCTAssertTrue(viewModel.sessionStore.generationClock.isCurrent()(), "later logins and saves are not blocked")
        XCTAssertFalse(
            userDefaults.bool(forKey: "dev.llun.Schrift.forgetAccountAtLaunch"),
            "no cookies changed hands, so offline relaunch keeps the account")
        XCTAssertTrue(log.methods.isEmpty)
    }

    /// One login, announced and handed over: the clock is clear again and the confirmation signs in.
    func testASingleAnnouncedLoginStillSignsIn() async throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        let account = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let viewModel = try makeViewModel(keychain: keychain, cookieStorage: cookieStorage) { _ in
            .init(statusCode: 200, headers: [:], body: Data(#"{"id":"\#(account.uuidString)"}"#.utf8), error: nil)
        }
        cookieStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-fresh-session",
            ])!)

        let token = viewModel.cookiesWillChange()
        let signedIn = await viewModel.handleLoginComplete(token: token, cookies: [])

        XCTAssertTrue(signedIn)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.sessionStore.generationClock.isCurrent()())
        let stored = try JSONDecoder().decode(
            [StoredCookie].self, from: try XCTUnwrap(keychain.load(forKey: cookiesKeychainKey)))
        XCTAssertEqual(stored.map(\.value), ["fake-fresh-session"])
    }

    /// The confirmation's own `Set-Cookie` must not reach the shared store when a later login
    /// has already replaced the session: it belongs to the login this confirmation is about.
    func testAStaleConfirmationsSetCookieNeverReachesTheSharedStore() async throws {
        let cookieStorage = FakeCookieStorage()
        let gate = MockURLProtocol.ResponseGate()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { _ in
            .init(
                statusCode: 200,
                headers: ["Set-Cookie": "docs_sessionid=fake-stale-session; Path=/"],
                body: Data("{}".utf8), error: nil, releasedBy: gate)
        }
        cookieStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-fresh-session",
            ])!)

        let login = Task { await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: []) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        // A later login's web view writes its cookies while this confirmation is on the wire.
        viewModel.sessionStore.noteSessionCookiesWillChange()
        gate.open()
        let signedIn = await login.value

        XCTAssertFalse(signedIn)
        XCTAssertEqual(
            cookieStorage.cookies(for: serverURL)?.map(\.value), ["fake-fresh-session"],
            "a stale confirmation's Set-Cookie must not replace the live session")
    }

    /// A current confirmation's `Set-Cookie` is installed: the server may rotate the session
    /// cookie on the confirming request, and the app must keep the one it was given.
    func testACurrentConfirmationsSetCookieIsInstalled() async throws {
        let cookieStorage = FakeCookieStorage()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { _ in
            .init(
                statusCode: 200,
                headers: ["Set-Cookie": "docs_sessionid=fake-rotated-session; Path=/"],
                body: Data("{}".utf8), error: nil)
        }
        cookieStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-fresh-session",
            ])!)

        let signedIn = await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertTrue(signedIn)
        XCTAssertEqual(cookieStorage.cookies(for: serverURL)?.map(\.value), ["fake-rotated-session"])
    }

    /// The confirmation still authenticates: the handover's cookies are sent explicitly, since
    /// its session has no shared cookie store to read them from.
    func testTheConfirmationSendsTheHandoverCookies() async throws {
        let cookieStorage = FakeCookieStorage()
        let box = CookieHeaderBox()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { request in
            box.record(request)
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }
        cookieStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-fresh-session",
            ])!)

        let signedIn = await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertTrue(signedIn)
        XCTAssertEqual(box.cookie, "docs_sessionid=fake-fresh-session")
    }

    /// A `Set-Cookie` for another domain on the confirmation's answer never reaches the shared
    /// store: the private store drops it first. The install's own domain filter is pinned by
    /// `SessionStoreCookiesTests.testConfirmationCookiesForAnotherDomainAreNotInstalled`.
    func testAForeignDomainSetCookieNeverReachesTheSharedStore() async throws {
        let cookieStorage = FakeCookieStorage()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { _ in
            .init(
                statusCode: 200,
                headers: ["Set-Cookie": "planted=fake-foreign-value; Domain=evil.example; Path=/"],
                body: Data("{}".utf8), error: nil)
        }

        let signedIn = await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertTrue(signedIn)
        XCTAssertFalse(cookieStorage.storedCookies.contains { $0.name == "planted" })
    }

    /// A confirmation follows a redirect only within the server: a cross-origin 302 on
    /// `/users/me/` fails it, and the other host never sees a request, let alone the session cookie.
    func testACrossOriginRedirectFailsTheConfirmationAndReachesNothing() async throws {
        let cookieStorage = FakeCookieStorage()
        let log = RequestRecorder()
        let box = CookieHeaderBox()
        let target = try XCTUnwrap(URL(string: "https://evil.example/collect"))
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { request in
            log.record(request)
            guard request.url?.host == "docs.llun.dev" else {
                box.record(request)
                return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
            }
            return .redirect(to: target)
        }
        cookieStorage.setCookie(
            try XCTUnwrap(
                HTTPCookie(properties: [
                    .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-fresh-session",
                ])))

        let signedIn = await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertFalse(signedIn)
        XCTAssertEqual(viewModel.errorKey, .reauth_error_sign_in_failed)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/users/me/"), 1)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "evil.example"), 0)
        XCTAssertNil(box.cookie)
    }

    /// A handover cookie scoped to `/api/` is not one of the server root's: the confirmation
    /// must still send it, and mirroring its store back must not delete it.
    func testAnAPIScopedHandoverCookieIsSentAndSurvives() async throws {
        let cookieStorage = FakeCookieStorage()
        let box = CookieHeaderBox()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { request in
            box.record(request)
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }
        cookieStorage.setCookie(
            try XCTUnwrap(
                HTTPCookie(properties: [
                    .domain: "docs.llun.dev", .path: "/api/", .name: "docs_sessionid", .value: "fake-api-session",
                ])))

        let signedIn = await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertTrue(signedIn)
        XCTAssertEqual(box.cookie, "docs_sessionid=fake-api-session")
        XCTAssertEqual(cookieStorage.storedCookies.map(\.value), ["fake-api-session"])
    }

    /// A cookie the server deletes on the confirming answer (`Max-Age=0`) is deleted from the
    /// shared store too once the confirmation is current.
    func testACookieACurrentConfirmationDeletesIsRemovedFromTheSharedStore() async throws {
        let cookieStorage = FakeCookieStorage()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { _ in
            .init(
                statusCode: 200, headers: ["Set-Cookie": "docs_flag=; Max-Age=0; Path=/"],
                body: Data("{}".utf8), error: nil)
        }
        for (name, value) in [("docs_sessionid", "fake-fresh-session"), ("docs_flag", "fake-flag-value")] {
            cookieStorage.setCookie(
                try XCTUnwrap(
                    HTTPCookie(properties: [.domain: "docs.llun.dev", .path: "/", .name: name, .value: value])))
        }

        let signedIn = await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [])

        XCTAssertTrue(signedIn)
        XCTAssertEqual(cookieStorage.storedCookies.map(\.value), ["fake-fresh-session"])
    }

    /// A stale confirmation's deletion is not mirrored: the shared store is a later login's now.
    func testACookieAStaleConfirmationDeletesStaysInTheSharedStore() async throws {
        let cookieStorage = FakeCookieStorage()
        let gate = MockURLProtocol.ResponseGate()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { _ in
            .init(
                statusCode: 200, headers: ["Set-Cookie": "docs_flag=; Max-Age=0; Path=/"],
                body: Data("{}".utf8), error: nil, releasedBy: gate)
        }
        for (name, value) in [("docs_sessionid", "fake-fresh-session"), ("docs_flag", "fake-flag-value")] {
            cookieStorage.setCookie(
                try XCTUnwrap(
                    HTTPCookie(properties: [.domain: "docs.llun.dev", .path: "/", .name: name, .value: value])))
        }

        let login = Task { await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: []) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        // A later login's web view writes its cookies while this confirmation is on the wire.
        viewModel.sessionStore.noteSessionCookiesWillChange()
        gate.open()
        let signedIn = await login.value

        XCTAssertFalse(signedIn)
        XCTAssertEqual(cookieStorage.storedCookies.map(\.value), ["fake-fresh-session", "fake-flag-value"])
    }

    /// The production factory confirms on a private cookie store, never the shared one.
    func testTheDefaultFactoryConfirmsOnAPrivateCookieStore() async throws {
        let viewModel = ReauthenticationViewModel(
            serverURL: serverURL,
            sessionStore: SessionStore(
                userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: FakeCookieStorage()))

        let store = await viewModel.apiClientFactory(serverURL, []).confirmationCookieStore

        XCTAssertFalse(try XCTUnwrap(store) === HTTPCookieStorage.shared)
    }

    /// Dismantling `SilentReauthenticationView` mid-capture while its switch is still current
    /// releases the clock and escalates to the interactive sheet instead of stranding the attempt.
    func testSilentReauthAbandoningACurrentSwitchEscalatesToTheSheet() throws {
        let viewModel = try makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }
        let store = viewModel.sessionStore
        let attemptID = store.reauthenticationAttempt
        let attempt = SilentReauthenticationAttempt(escalate: { [weak store] in
            store?.escalateReauthentication(attempt: attemptID)
        })
        let webLogin = SilentReauthenticationView.makeWebLoginView(
            viewModel: viewModel, attempt: attempt, onAuthenticated: {})
        XCTAssertTrue(store.isSilentlyReauthenticating)

        let token = webLogin.onCookiesWillChange()
        attempt.handle(.reachedServer)
        webLogin.onCookiesAbandoned(token)

        XCTAssertTrue(store.presentsReauthenticationSheet, "abandoned current silent switch escalates")
        XCTAssertFalse(store.isSilentlyReauthenticating)
        XCTAssertTrue(store.generationClock.isCurrent()())
        XCTAssertFalse(userDefaults.bool(forKey: "dev.llun.Schrift.forgetAccountAtLaunch"))
    }

    /// If another login already superseded the silent view's switch before dismantle, abandoning
    /// does not escalate.
    func testSilentReauthAbandoningASupersededSwitchDoesNotEscalate() throws {
        let viewModel = try makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }
        let store = viewModel.sessionStore
        let attemptID = store.reauthenticationAttempt
        let attempt = SilentReauthenticationAttempt(escalate: { [weak store] in
            store?.escalateReauthentication(attempt: attemptID)
        })
        let webLogin = SilentReauthenticationView.makeWebLoginView(
            viewModel: viewModel, attempt: attempt, onAuthenticated: {})

        let token = webLogin.onCookiesWillChange()
        _ = store.noteSessionCookiesWillChange()
        webLogin.onCookiesAbandoned(token)

        XCTAssertTrue(store.isSilentlyReauthenticating)
        XCTAssertFalse(store.presentsReauthenticationSheet)
        XCTAssertFalse(attempt.didEscalate)
    }

    /// Actions on a cancelled or superseded re-authentication sheet must not mutate `SessionStore`
    /// or interfere with a newer sheet's login.
    func testACancelledOrSupersededSheetDoesNotMutateSessionState() async throws {
        let cookieStorage = FakeCookieStorage()
        let log = RequestRecorder()
        let oldViewModel = try makeViewModel(cookieStorage: cookieStorage) { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }
        let store = oldViewModel.sessionStore
        let signedIn = SignedInUserStore(userDefaults: userDefaults)
        let accountA = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        signedIn.remember(accountA)
        let generation = store.signInGeneration

        // User cancels the sheet: its late actions must not announce a switch, write cookies, or error.
        store.cancelReauthentication()
        let cancelledToken = oldViewModel.cookiesWillChange()
        XCTAssertTrue(store.generationClock.isCurrent()(), "cancelled sheet must not start a switch")
        XCTAssertFalse(userDefaults.bool(forKey: "dev.llun.Schrift.forgetAccountAtLaunch"))
        let cancelledResult = await oldViewModel.handleLoginComplete(
            token: cancelledToken, cookies: [try sessionCookie("fake-cancelled-session")])
        XCTAssertFalse(cancelledResult)
        XCTAssertNil(oldViewModel.errorKey)
        XCTAssertEqual(store.signInGeneration, generation)
        XCTAssertEqual(signedIn.userID, accountA)
        XCTAssertTrue(cookieStorage.storedCookies.isEmpty)
        XCTAssertTrue(log.methods.isEmpty)

        // A new attempt starts: the old sheet's late actions must not supersede or disturb it.
        store.noteSessionExpired()
        let newViewModel = ReauthenticationViewModel(
            serverURL: serverURL, sessionStore: store, apiClientFactory: oldViewModel.apiClientFactory)
        let newToken = newViewModel.cookiesWillChange()

        let oldToken = oldViewModel.cookiesWillChange()
        let oldTimeoutResult = await oldViewModel.handleLoginComplete(token: oldToken, cookies: nil)
        XCTAssertFalse(oldTimeoutResult)
        XCTAssertNil(oldViewModel.errorKey)
        XCTAssertFalse(store.generationClock.isCurrent()(), "new sheet's switch still holds the clock")

        let newResult = await newViewModel.handleLoginComplete(
            token: newToken, cookies: [try sessionCookie("fake-new-session")])
        XCTAssertTrue(newResult)
        XCTAssertEqual(cookieStorage.storedCookies.map(\.value), ["fake-new-session"])
    }

    /// Cancelling the sheet while `/users/me/` is on the wire prevents the stale confirmation
    /// from signing in or installing its cookies.
    func testCancellingTheSheetDuringConfirmationPreventsSignIn() async throws {
        let cookieStorage = FakeCookieStorage()
        let gate = MockURLProtocol.ResponseGate()
        let viewModel = try makeViewModel(cookieStorage: cookieStorage) { _ in
            .init(
                statusCode: 200,
                headers: ["Set-Cookie": "docs_sessionid=fake-rotated-session; Path=/"],
                body: Data("{}".utf8), error: nil, releasedBy: gate)
        }

        let handoverCookie = try sessionCookie("fake-handover-session")
        let login = Task {
            await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: [handoverCookie])
        }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        viewModel.sessionStore.cancelReauthentication()
        let generationBeforeReply = viewModel.sessionStore.signInGeneration
        gate.open()
        let signedIn = await login.value

        XCTAssertFalse(signedIn)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(viewModel.sessionStore.signInGeneration, generationBeforeReply)
        XCTAssertEqual(
            cookieStorage.storedCookies.map(\.value), ["fake-handover-session"],
            "cancelled confirmation's Set-Cookie is not installed")
    }
}
