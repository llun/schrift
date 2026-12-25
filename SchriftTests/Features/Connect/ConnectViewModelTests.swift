import XCTest

@testable import Schrift
@testable import SchriftCore

private final class LockedHosts: @unchecked Sendable {
    private let lock = NSLock()
    private var hosts: [String] = []
    func record(_ host: String?) { lock.withLock { hosts.append(host ?? "") } }
    var all: [String] { lock.withLock { hosts } }
}

// File-scope so the `@Sendable` stub handlers can read them off the main actor.
private let identityStub = MockURLProtocol.Stub(
    statusCode: 200, headers: [:],
    body: Data(#"{"id":"11111111-1111-4111-8111-111111111111"}"#.utf8), error: nil)
private let docs6ConfigStub = MockURLProtocol.Stub(
    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil)
/// A Docs 6 config that also names its yhub org, so the remembered config can be checked for
/// the collaboration org the native editor's offline create needs.
private let docs6ConfigWithOrgStub = MockURLProtocol.Stub(
    statusCode: 200, headers: [:],
    body: Data(
        #"{"RELEASE_VERSION":"6.0.0","COLLABORATION_WS_URL":"https://docs.llun.dev/ws/v1/acme"}"#.utf8),
    error: nil)
private let legacyConfigStub = MockURLProtocol.Stub(
    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"5.4.1"}"#.utf8), error: nil)

@MainActor
final class ConnectViewModelTests: XCTestCase {
    private var userDefaults: UserDefaults!
    private let suiteName = "dev.llun.Schrift.tests.ConnectViewModelTests"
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
        serverCapabilities: ServerCapabilityStore? = nil,
        serverConfigStore: ServerConfigStore? = nil,
        keychain: FakeKeychainStore = FakeKeychainStore(),
        cookieStorage: FakeCookieStorage = FakeCookieStorage(),
        pendingWebDataClear: @escaping () -> Task<Void, Never>? = { nil },
        stub: @escaping @Sendable (URLRequest) -> MockURLProtocol.Stub
    ) -> ConnectViewModel {
        MockURLProtocol.stubHandler = stub
        let sessionStore = SessionStore(
            userDefaults: userDefaults, keychain: keychain, cookieStorage: cookieStorage)
        let recentServers = RecentServersStore(userDefaults: userDefaults)
        return ConnectViewModel(
            sessionStore: sessionStore,
            recentServers: recentServers,
            serverCapabilities: serverCapabilities ?? ServerCapabilityStore(userDefaults: userDefaults),
            serverConfigStore: serverConfigStore ?? ServerConfigStore(userDefaults: userDefaults),
            apiClientFactory: { serverURL, cookies in
                DocsAPIClient.confirmation(
                    serverURL: serverURL, cookies: cookies,
                    configuration: MockURLProtocol.routing(DocsAPIClient.confirmationConfiguration()))
            },
            pendingWebDataClear: pendingWebDataClear
        )
    }

    /// The login sheet's handover, for the server it was opened for.
    private func completeLogin(_ viewModel: ConnectViewModel) async throws {
        let serverURL = try XCTUnwrap(viewModel.pendingServerURL)
        let attempt = viewModel.loginAttempt
        await viewModel.loginDidFinish(
            attempt: attempt, token: viewModel.loginWillChangeCookies(attempt: attempt), cookies: [],
            serverURL: serverURL)
    }

    /// What a login web view captures: the server's session cookie.
    private func sessionCookie(_ value: String) throws -> HTTPCookie {
        try XCTUnwrap(
            HTTPCookie(properties: [.domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: value]))
    }

    /// Answers `/users/me/` and `/config/` separately: sign-in now asks both, and one blanket
    /// response would make the config answer depend on the identity fixture.
    /// Matched on `absoluteString`: `URL.path` drops the trailing slash.
    private func signInStub(
        identity: MockURLProtocol.Stub, config: MockURLProtocol.Stub
    ) -> @Sendable (URLRequest) -> MockURLProtocol.Stub {
        { request in
            request.url?.absoluteString.hasSuffix("/config/") == true ? config : identity
        }
    }

    func testStartSignInWithValidInputPresentsWebLogin() {
        let viewModel = makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.serverURLInput = "docs.llun.dev"

        viewModel.startSignIn()

        XCTAssertTrue(viewModel.isPresentingWebLogin)
        XCTAssertEqual(viewModel.pendingServerURL?.absoluteString, "https://docs.llun.dev")
        XCTAssertNil(viewModel.errorKey)
    }

    func testStartSignInWithInvalidInputShowsErrorAndDoesNotPresent() {
        let viewModel = makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.serverURLInput = "   "

        viewModel.startSignIn()

        XCTAssertFalse(viewModel.isPresentingWebLogin)
        XCTAssertEqual(viewModel.errorKey, .connect_error_invalid_server)
    }

    /// Return in the server field calls `startSignIn` too: it must not reopen or restart a login.
    func testStartSignInDoesNothingWhileTheLoginSheetIsOpen() {
        let viewModel = makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        viewModel.serverURLInput = "other.example"

        viewModel.startSignIn()

        XCTAssertTrue(viewModel.isPresentingWebLogin)
        XCTAssertEqual(viewModel.pendingServerURL?.absoluteString, "https://docs.llun.dev")
    }

    func testStartSignInDoesNothingWhileSigningIn() {
        let viewModel = makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.isSigningIn = true

        viewModel.startSignIn()

        XCTAssertFalse(viewModel.isPresentingWebLogin)
        XCTAssertNil(viewModel.pendingServerURL)
    }

    func testHandleLoginCompleteSuccessSignsInAndRecordsRecentServer() async throws {
        let viewModel = makeViewModel(
            stub: signInStub(
                identity: .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil),
                config: docs6ConfigStub))
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertFalse(viewModel.isPresentingWebLogin)
        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertEqual(viewModel.sessionStore.serverURL?.absoluteString, "https://docs.llun.dev")
        XCTAssertEqual(viewModel.recentServers.servers.map(\.absoluteString), ["https://docs.llun.dev"])
        XCTAssertNil(viewModel.errorKey)
    }

    func testHandleLoginCompleteFailureShowsErrorAndDoesNotSignIn() async throws {
        let viewModel = makeViewModel { _ in .init(statusCode: 401, headers: [:], body: Data(), error: nil) }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertEqual(viewModel.errorKey, .connect_error_sign_in_failed)
        XCTAssertTrue(viewModel.recentServers.servers.isEmpty)
    }

    /// The same handover the re-login sheet makes, and it goes through the same call for the
    /// same reason. Reaching this screen normally means a sign-out has already emptied both
    /// identity stores, so there is usually nothing to forget — but the cookies are live either
    /// way, and a rule that holds only because of what some *other* path happens to have done
    /// is one a later path can quietly break.
    func testAFailedConfirmationForgetsWhoeverTheIdentityStoresStillName() async throws {
        let viewModel = makeViewModel { _ in .init(statusCode: 500, headers: [:], body: Data(), error: nil) }
        let signedIn = SignedInUserStore(userDefaults: userDefaults)
        let previousUser = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        signedIn.remember(previousUser)
        CurrentUserCacheStore(userDefaults: userDefaults)
            .remember(CurrentUser(id: previousUser, email: "ada@example.org"))
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertEqual(viewModel.errorKey, .connect_error_sign_in_failed)
        XCTAssertNil(signedIn.userID)
        XCTAssertNil(CurrentUserCacheStore(userDefaults: userDefaults).user)
    }

    func testSelectRecentServerPresentsWebLoginForThatServer() {
        let viewModel = makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        let url = URL(string: "https://old.example.com")!

        viewModel.selectRecentServer(url)

        XCTAssertTrue(viewModel.isPresentingWebLogin)
        XCTAssertEqual(viewModel.pendingServerURL, url)
        XCTAssertEqual(
            viewModel.serverURLInput, "https://old.example.com",
            "the field reads what the sheet signs in to, so its error cannot name another address")
    }

    // MARK: - The login sheet's states

    /// A page that cannot load is the mistyped-host/unreachable-server case: the chain never
    /// reaches the app, so the sheet has to say why instead of sitting on a blank page forever.
    func testAFailedLoginPageLoadShowsTheErrorAndANewLoadClearsIt() {
        let viewModel = makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        viewModel.loginDidProgress(attempt: viewModel.loginAttempt, .navigating)
        XCTAssertTrue(viewModel.isLoadingLoginPage)

        viewModel.loginDidProgress(attempt: viewModel.loginAttempt, .failed)

        XCTAssertFalse(viewModel.isLoadingLoginPage)
        XCTAssertEqual(viewModel.errorKey, .connect_error_login_page_failed)
        XCTAssertTrue(viewModel.isPresentingWebLogin, "the sheet stays, so the error is where the user is")

        viewModel.loginDidProgress(attempt: viewModel.loginAttempt, .navigating)

        XCTAssertTrue(viewModel.isLoadingLoginPage)
        XCTAssertNil(viewModel.errorKey, "a new load is the retry: the failure is cleared")
    }

    /// A page coming to rest is not a failure — an IdP login form is exactly where the user is
    /// about to type — so only the spinner stops.
    func testAPageComingToRestOnlyStopsTheSpinner() {
        let viewModel = makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        viewModel.loginDidProgress(attempt: viewModel.loginAttempt, .navigating)

        viewModel.loginDidProgress(attempt: viewModel.loginAttempt, .stopped)

        XCTAssertFalse(viewModel.isLoadingLoginPage)
        XCTAssertNil(viewModel.errorKey)
    }

    /// A 404 from a host that is no Docs server finishes like any page: it must not spin forever.
    func testAServerPageThatIsNotTheAppShowsTheError() {
        let viewModel = makeViewModel { _ in .init(statusCode: 200, headers: [:], body: Data(), error: nil) }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        viewModel.loginDidProgress(attempt: viewModel.loginAttempt, .navigating)

        viewModel.loginDidProgress(attempt: viewModel.loginAttempt, .deadEnd)

        XCTAssertFalse(viewModel.isLoadingLoginPage)
        XCTAssertEqual(viewModel.errorKey, .connect_error_login_page_failed)
        XCTAssertTrue(viewModel.canRetryLoginPage)
    }

    /// "Try again" reloads the same already-validated start URL in a fresh web view and ignores
    /// late progress or completion callbacks from the replaced attempt.
    func testTryAgainReloadsTheSameServerInAFreshAttemptAndIgnoresLateCallbacks() async throws {
        let viewModel = makeViewModel { _ in identityStub }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        let firstAttempt = viewModel.loginAttempt
        let originalURL = try XCTUnwrap(viewModel.pendingServerURL)
        // Mutating the field behind the sheet must not change what Try again reloads.
        viewModel.serverURLInput = "other.example"

        viewModel.loginDidProgress(attempt: firstAttempt, .failed)
        XCTAssertTrue(viewModel.canRetryLoginPage)

        viewModel.retryLoginPage()

        XCTAssertEqual(viewModel.loginAttempt, firstAttempt + 1)
        XCTAssertTrue(viewModel.isLoadingLoginPage)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertFalse(viewModel.canRetryLoginPage)
        XCTAssertEqual(viewModel.pendingServerURL, originalURL)
        XCTAssertTrue(viewModel.isPresentingWebLogin)

        // Late progress and completion from the replaced web view change nothing.
        viewModel.loginDidProgress(attempt: firstAttempt, .failed)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.isLoadingLoginPage)
        let staleToken = viewModel.loginWillChangeCookies(attempt: firstAttempt)
        await viewModel.loginDidFinish(
            attempt: firstAttempt, token: staleToken, cookies: [try sessionCookie("fake-stale-retry")],
            serverURL: originalURL)
        XCTAssertTrue(viewModel.isPresentingWebLogin)
        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertTrue(viewModel.sessionStore.generationClock.isCurrent()())

        // Once the sheet is dismissed, Try again is unavailable and does nothing.
        let attemptBeforeCancel = viewModel.loginAttempt
        viewModel.loginDidProgress(attempt: attemptBeforeCancel, .failed)
        viewModel.cancelWebLogin()
        XCTAssertFalse(viewModel.canRetryLoginPage)
        viewModel.retryLoginPage()
        XCTAssertEqual(viewModel.loginAttempt, attemptBeforeCancel)
        XCTAssertFalse(viewModel.isLoadingLoginPage)
    }

    /// The web view outlives Cancel by the sheet's dismissal animation, so its answer can land
    /// after it, before anything abandoned the capture.
    func testAnAnswerAfterCancelSignsNobodyIn() async throws {
        let log = RequestRecorder()
        let viewModel = makeViewModel { request in
            log.record(request)
            return identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        let serverURL = try XCTUnwrap(viewModel.pendingServerURL)
        let attempt = viewModel.loginAttempt
        let token = viewModel.loginWillChangeCookies(attempt: attempt)

        viewModel.cancelWebLogin()
        await viewModel.loginDidFinish(
            attempt: attempt, token: token, cookies: [try sessionCookie("fake-cancelled-session")],
            serverURL: serverURL)

        XCTAssertFalse(viewModel.isPresentingWebLogin)
        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertNil(viewModel.errorKey, "a cancelled login is not a failed one")
        XCTAssertTrue(log.methods.isEmpty, "the late answer sends nothing")
        XCTAssertTrue(viewModel.sessionStore.generationClock.isCurrent()(), "the next sign-in is not blocked")
        XCTAssertTrue(viewModel.recentServers.servers.isEmpty)
    }

    /// Cancel, then another sign-in at once: the first login's page must not close or sign in
    /// through the second one's sheet.
    func testAnEarlierLoginsPageLeavesTheNextSheetAlone() async throws {
        let viewModel = makeViewModel { _ in identityStub }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        let first = viewModel.loginAttempt
        viewModel.cancelWebLogin()
        viewModel.startSignIn()

        viewModel.loginDidProgress(attempt: first, .failed)
        XCTAssertNil(viewModel.errorKey)
        let token = viewModel.loginWillChangeCookies(attempt: first)
        await viewModel.loginDidFinish(
            attempt: first, token: token, cookies: [try sessionCookie("fake-earlier-session")],
            serverURL: try XCTUnwrap(viewModel.pendingServerURL))

        XCTAssertTrue(viewModel.isPresentingWebLogin)
        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
    }

    /// An identity the client cannot parse is "signed in, identity unknown", never a blocked
    /// sign-in: the old confirmation accepted any JSON object, and Home learns the id later.
    func testAnUnparseableIdentitySignsInWithTheIdentityUnknown() async throws {
        let viewModel = makeViewModel(
            stub: signInStub(
                identity: .init(statusCode: 200, headers: [:], body: Data(#"{"id":"not-a-uuid"}"#.utf8), error: nil),
                config: docs6ConfigStub))
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID)
    }

    // MARK: - Docs 6 requirement

    func testADocs6ServerSignsInAndRecordsTheCapability() async throws {
        let capabilities = ServerCapabilityStore(userDefaults: userDefaults)
        let log = RequestRecorder()
        let viewModel = makeViewModel(serverCapabilities: capabilities) { request in
            log.record(request)
            return request.url?.absoluteString.hasSuffix("/config/") == true ? docs6ConfigStub : identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertEqual(capabilities.capability(forServerOrigin: "https://docs.llun.dev"), .docs6)
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "/api/v1.0/config/"), 1)
    }

    /// The whole config is kept, not just the capability: the native editor's offline create
    /// needs the collaboration org, and RootView's hook only fills it later.
    func testADocs6SignInRemembersTheFullConfigForTheOrigin() async throws {
        let configs = ServerConfigStore(userDefaults: userDefaults)
        let viewModel = makeViewModel(serverConfigStore: configs) { request in
            request.url?.absoluteString.hasSuffix("/config/") == true ? docs6ConfigWithOrgStub : identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        let config = configs.config(forServerOrigin: "https://docs.llun.dev")
        XCTAssertEqual(config?.releaseVersion, "6.0.0")
        XCTAssertEqual(config?.collaborationOrg, "acme")
    }

    func testALegacyServerRefusesSignInWithTheUnsupportedErrorAndRecordsLegacy() async throws {
        let capabilities = ServerCapabilityStore(userDefaults: userDefaults)
        let viewModel = makeViewModel(serverCapabilities: capabilities) { request in
            request.url?.absoluteString.hasSuffix("/config/") == true ? legacyConfigStub : identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertEqual(viewModel.errorKey, .server_unsupported)
        XCTAssertTrue(viewModel.recentServers.servers.isEmpty)
        XCTAssertEqual(capabilities.capability(forServerOrigin: "https://docs.llun.dev"), .legacy)
    }

    /// A 404 for `config/` proves nothing (a proxy mid-rollout answers one too): the sign-in
    /// proceeds, and a stale cached legacy for the server is cleared rather than kept.
    func testAConfigRoute404SignsInAndClearsAStaleLegacy() async throws {
        let capabilities = ServerCapabilityStore(userDefaults: userDefaults)
        capabilities.record(.legacy, forServerOrigin: "https://docs.llun.dev")
        let viewModel = makeViewModel(serverCapabilities: capabilities) { request in
            request.url?.absoluteString.hasSuffix("/config/") == true
                ? .init(statusCode: 404, headers: ["Content-Type": "text/html"], body: Data(), error: nil)
                : identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertNil(capabilities.capability(forServerOrigin: "https://docs.llun.dev"))
    }

    /// A config fetch that proves nothing is *unknown*, never legacy: the sign-in proceeds and
    /// the launch gate re-checks next time.
    func testAConfigFetchFailureSignsInAndRecordsUnknown() async throws {
        let capabilities = ServerCapabilityStore(userDefaults: userDefaults)
        let viewModel = makeViewModel(serverCapabilities: capabilities) { request in
            request.url?.absoluteString.hasSuffix("/config/") == true
                ? .init(statusCode: 0, headers: [:], body: Data(), error: URLError(.notConnectedToInternet))
                : identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertNil(capabilities.capability(forServerOrigin: "https://docs.llun.dev"))
    }

    /// A sign-in started while the sign-out's wipe of the web view's store is still running
    /// opens the login only after it, so the previous IdP session cannot answer it.
    func testTheWebLoginWaitsForAWipeStillUnderWay() async throws {
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let clear = Task { for await _ in gate.stream { return } }
        let viewModel = makeViewModel(pendingWebDataClear: { clear }) { _ in
            .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }
        viewModel.serverURLInput = "https://docs.llun.dev"

        viewModel.startSignIn()
        await waitAndConfirmNever { viewModel.isPresentingWebLogin }

        gate.continuation.yield()
        await waitUntil { viewModel.isPresentingWebLogin }
        XCTAssertTrue(viewModel.isPresentingWebLogin)
    }

    /// Correcting the address to something invalid while waiting cancels the earlier wait.
    func testAnInvalidRetryWhileWaitingOpensNoLogin() async throws {
        let gate = AsyncStream<Void>.makeStream()
        defer { gate.continuation.finish() }
        let clear = Task { for await _ in gate.stream { return } }
        let viewModel = makeViewModel(pendingWebDataClear: { clear }) { _ in
            .init(statusCode: 200, headers: [:], body: Data("{}".utf8), error: nil)
        }
        viewModel.serverURLInput = "https://docs.llun.dev"
        viewModel.startSignIn()
        viewModel.serverURLInput = "not a server"
        viewModel.startSignIn()

        gate.continuation.yield()
        await clear.value
        await waitAndConfirmNever { viewModel.isPresentingWebLogin }
        XCTAssertEqual(viewModel.errorKey, .connect_error_invalid_server)
    }

    /// A second login's web view writes its cookies while this confirmation is still fetching
    /// the server config. `noteSessionCookiesWillChange` moves the clock but not
    /// `signInGeneration`, so without the clock check the earlier confirmation signed in —
    /// snapshotting the *new* login's live cookies under the *earlier* account.
    func testALaterLoginsCookieWriteStopsAnEarlierConfirmationFromSigningIn() async throws {
        let keychain = FakeKeychainStore()
        let gate = MockURLProtocol.ResponseGate()
        let viewModel = makeViewModel(keychain: keychain) { request in
            request.url?.absoluteString.hasSuffix("/config/") == true
                ? .init(
                    statusCode: 200, headers: [:], body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8),
                    error: nil, releasedBy: gate)
                : identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        let login = Task { try await completeLogin(viewModel) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        // A second login's web view writes its cookies before its own completion runs.
        viewModel.sessionStore.noteSessionCookiesWillChange()
        gate.open()
        try await login.value

        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertNil(viewModel.errorKey, "superseded, not failed")
        XCTAssertTrue(viewModel.recentServers.servers.isEmpty)
        XCTAssertNil(try keychain.load(forKey: cookiesKeychainKey), "the new login's cookies must not be snapshotted")
        XCTAssertNil(SignedInUserStore(userDefaults: userDefaults).userID, "nor its account remembered")
    }

    /// A current confirmation's own `Set-Cookie` is installed into the shared store.
    func testACurrentConfirmationsSetCookieIsInstalled() async throws {
        let cookieStorage = FakeCookieStorage()
        let viewModel = makeViewModel(
            cookieStorage: cookieStorage,
            stub: signInStub(
                identity: .init(
                    statusCode: 200,
                    headers: ["Set-Cookie": "docs_sessionid=fake-rotated-session; Path=/"],
                    body: Data("{}".utf8), error: nil),
                config: docs6ConfigStub))
        cookieStorage.setCookie(
            HTTPCookie(properties: [
                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-fresh-session",
            ])!)
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertEqual(
            cookieStorage.cookies(for: URL(string: "https://docs.llun.dev")!)?.map(\.value),
            ["fake-rotated-session"])
    }

    /// A `config/` answer that resets the session (200, 401, a refused real 302, 5xx; Max-Age=0 or a
    /// clobbering value) must not reach the shared store or the Keychain snapshot: only `users/me/`'s answer counts.
    func testAConfigAnswerThatResetsTheSessionNeverReplacesTheConfirmedCookie() async throws {
        let resets = ["docs_sessionid=; Max-Age=0; Path=/", "docs_sessionid=fake-clobbered; Path=/"]
        let evil = try XCTUnwrap(URL(string: "https://evil.example/"))
        let configs: [(Int, [String: String])] = [(200, [:]), (401, [:]), (502, [:]), (302, [:])]
        for identityCookie in [nil, "docs_sessionid=fake-rotated-session; Path=/"] {
            for reset in resets {
                for (status, extra) in configs {
                    MockURLProtocol.reset()
                    let keychain = FakeKeychainStore()
                    let cookieStorage = FakeCookieStorage()
                    var identityHeaders: [String: String] = [:]
                    if let identityCookie { identityHeaders["Set-Cookie"] = identityCookie }
                    var configHeaders = extra
                    configHeaders["Set-Cookie"] = reset
                    let configStub: MockURLProtocol.Stub =
                        status == 302
                        ? .redirect(to: evil, headers: configHeaders)
                        : .init(
                            statusCode: status, headers: configHeaders,
                            body: Data(status == 200 ? #"{"RELEASE_VERSION":"6.0.0"}"#.utf8 : "{}".utf8),
                            error: nil)
                    let hosts = LockedHosts()
                    let answer = signInStub(
                        identity: .init(
                            statusCode: 200, headers: identityHeaders,
                            body: Data(#"{"id":"11111111-1111-4111-8111-111111111111"}"#.utf8), error: nil),
                        config: configStub)
                    let viewModel = makeViewModel(keychain: keychain, cookieStorage: cookieStorage) { request in
                        hosts.record(request.url?.host)
                        return answer(request)
                    }
                    cookieStorage.setCookie(
                        try XCTUnwrap(
                            HTTPCookie(properties: [
                                .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid",
                                .value: "fake-fresh-session",
                            ])))
                    viewModel.serverURLInput = "docs.llun.dev"
                    viewModel.startSignIn()

                    try await completeLogin(viewModel)

                    let context = "config \(status), reset \(reset), identity \(identityCookie ?? "none")"
                    let expected = identityCookie == nil ? "fake-fresh-session" : "fake-rotated-session"
                    XCTAssertTrue(viewModel.sessionStore.isAuthenticated, context)
                    XCTAssertFalse(hosts.all.contains("evil.example"), "refused redirect was followed: \(context)")
                    XCTAssertEqual(cookieStorage.storedCookies.map(\.value), [expected], context)
                    let snapshot = try XCTUnwrap(try keychain.load(forKey: cookiesKeychainKey), context)
                    XCTAssertTrue(String(decoding: snapshot, as: UTF8.self).contains(expected), context)
                    XCTAssertFalse(String(decoding: snapshot, as: UTF8.self).contains("fake-clobbered"), context)
                }
            }
        }
    }

    /// A confirmation a later login overtakes on the wire leaves the shared store as that login
    /// wrote it: its own `Set-Cookie` stays in its private store.
    func testAStaleConfirmationsSetCookieNeverReachesTheSharedStore() async throws {
        let cookieStorage = FakeCookieStorage()
        let gate = MockURLProtocol.ResponseGate()
        let viewModel = makeViewModel(cookieStorage: cookieStorage) { request in
            request.url?.absoluteString.hasSuffix("/config/") == true
                ? .init(
                    statusCode: 200, headers: [:],
                    body: Data(#"{"RELEASE_VERSION":"6.0.0"}"#.utf8), error: nil, releasedBy: gate)
                : .init(
                    statusCode: 200, headers: ["Set-Cookie": "docs_sessionid=fake-stale-session; Path=/"],
                    body: Data(#"{"id":"11111111-1111-4111-8111-111111111111"}"#.utf8), error: nil)
        }
        cookieStorage.setCookie(
            try XCTUnwrap(
                HTTPCookie(properties: [
                    .domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake-fresh-session",
                ])))
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        let login = Task { try await completeLogin(viewModel) }
        await waitUntil { MockURLProtocol.deferredDeliveryCount == 1 }
        viewModel.sessionStore.noteSessionCookiesWillChange()
        gate.open()
        try await login.value

        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertEqual(cookieStorage.storedCookies.map(\.value), ["fake-fresh-session"])
    }

    /// A handover a later login has already overtaken sends nothing: its cookies are not the live ones.
    func testAnOvertakenHandoverSendsNoRequest() async throws {
        let log = RequestRecorder()
        let viewModel = makeViewModel { request in
            log.record(request)
            return identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        let serverURL = try XCTUnwrap(viewModel.pendingServerURL)
        let token = viewModel.cookiesWillChange()
        // A later login's web view writes its cookies before this handover completes.
        viewModel.sessionStore.noteSessionCookiesWillChange()

        await viewModel.handleLoginComplete(token: token, cookies: [], serverURL: serverURL)

        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(log.methods.isEmpty)
    }

    /// Two logins overlap and the later one hands over and confirms first. The earlier login's
    /// cookie capture landing afterwards must change nothing: before, its handover wrote its
    /// cookies over the later session, forgot the confirmed account, and — the clock then
    /// clear — signed itself in instead.
    func testALateCaptureFromASupersededLoginLeavesTheLaterLoginSignedIn() async throws {
        let keychain = FakeKeychainStore()
        let cookieStorage = FakeCookieStorage()
        let log = RequestRecorder()
        let viewModel = makeViewModel(keychain: keychain, cookieStorage: cookieStorage) { request in
            log.record(request)
            return request.url?.absoluteString.hasSuffix("/config/") == true ? docs6ConfigStub : identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        let serverURL = try XCTUnwrap(viewModel.pendingServerURL)
        let first = viewModel.cookiesWillChange()
        let second = viewModel.cookiesWillChange()

        await viewModel.handleLoginComplete(
            token: second, cookies: [try sessionCookie("fake-second-session")], serverURL: serverURL)
        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        let generation = viewModel.sessionStore.signInGeneration
        let requests = log.methods.count
        viewModel.isPresentingWebLogin = true  // a sheet the late callback must not close

        await viewModel.handleLoginComplete(
            token: first, cookies: [try sessionCookie("fake-first-session")], serverURL: serverURL)

        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.isPresentingWebLogin)
        XCTAssertEqual(log.methods.count, requests, "the superseded login sends nothing")
        XCTAssertEqual(viewModel.sessionStore.signInGeneration, generation)
        XCTAssertEqual(
            SignedInUserStore(userDefaults: userDefaults).userID,
            UUID(uuidString: "11111111-1111-4111-8111-111111111111"))
        XCTAssertEqual(cookieStorage.storedCookies.map(\.value), ["fake-second-session"])
        let stored = try JSONDecoder().decode(
            [StoredCookie].self, from: try XCTUnwrap(keychain.load(forKey: cookiesKeychainKey)))
        XCTAssertEqual(stored.map(\.value), ["fake-second-session"])
    }

    /// A cookie capture that never answered releases the clock and fails like any sign-in.
    func testACaptureThatTimedOutReleasesTheClockAndReportsSignInFailed() async throws {
        let log = RequestRecorder()
        let viewModel = makeViewModel { request in
            log.record(request)
            return identityStub
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        let serverURL = try XCTUnwrap(viewModel.pendingServerURL)

        await viewModel.handleLoginComplete(token: viewModel.cookiesWillChange(), cookies: nil, serverURL: serverURL)

        XCTAssertEqual(viewModel.errorKey, .connect_error_sign_in_failed)
        XCTAssertFalse(viewModel.isPresentingWebLogin)
        XCTAssertTrue(viewModel.sessionStore.generationClock.isCurrent()(), "the next sign-in is not blocked")
        XCTAssertFalse(userDefaults.bool(forKey: "dev.llun.Schrift.forgetAccountAtLaunch"))
        XCTAssertFalse(viewModel.sessionStore.isAuthenticated)
        XCTAssertTrue(log.methods.isEmpty)
    }

    /// A timed-out capture a later login already superseded is stale: that login owns the sheet.
    func testASupersededCaptureThatTimedOutReportsNothing() async throws {
        let viewModel = makeViewModel { _ in identityStub }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()
        let serverURL = try XCTUnwrap(viewModel.pendingServerURL)
        let first = viewModel.cookiesWillChange()
        _ = viewModel.cookiesWillChange()
        viewModel.isPresentingWebLogin = true

        await viewModel.handleLoginComplete(token: first, cookies: nil, serverURL: serverURL)

        XCTAssertNil(viewModel.errorKey)
        XCTAssertTrue(viewModel.isPresentingWebLogin)
        XCTAssertFalse(viewModel.sessionStore.generationClock.isCurrent()(), "the later login still holds the clock")
    }

    /// A cookie the server deletes on the confirming answer is deleted from the shared store
    /// too, once the login is still current after the config fetch.
    func testACookieACurrentConfirmationDeletesIsRemovedFromTheSharedStore() async throws {
        let cookieStorage = FakeCookieStorage()
        let viewModel = makeViewModel(
            cookieStorage: cookieStorage,
            stub: signInStub(
                identity: .init(
                    statusCode: 200, headers: ["Set-Cookie": "docs_flag=; Max-Age=0; Path=/"],
                    body: Data(#"{"id":"11111111-1111-4111-8111-111111111111"}"#.utf8), error: nil),
                config: docs6ConfigStub))
        for (name, value) in [("docs_sessionid", "fake-fresh-session"), ("docs_flag", "fake-flag-value")] {
            cookieStorage.setCookie(
                try XCTUnwrap(
                    HTTPCookie(properties: [.domain: "docs.llun.dev", .path: "/", .name: name, .value: value])))
        }
        viewModel.serverURLInput = "docs.llun.dev"
        viewModel.startSignIn()

        try await completeLogin(viewModel)

        XCTAssertTrue(viewModel.sessionStore.isAuthenticated)
        XCTAssertEqual(cookieStorage.storedCookies.map(\.value), ["fake-fresh-session"])
    }

    /// The production factory confirms on a private cookie store, never the shared one.
    func testTheDefaultFactoryConfirmsOnAPrivateCookieStore() async throws {
        let viewModel = ConnectViewModel(
            sessionStore: SessionStore(
                userDefaults: userDefaults, keychain: FakeKeychainStore(), cookieStorage: FakeCookieStorage()),
            recentServers: RecentServersStore(userDefaults: userDefaults),
            serverCapabilities: ServerCapabilityStore(userDefaults: userDefaults),
            serverConfigStore: ServerConfigStore(userDefaults: userDefaults))
        let serverURL = try XCTUnwrap(URL(string: "https://docs.llun.dev"))

        let store = await viewModel.apiClientFactory(serverURL, []).confirmationCookieStore

        XCTAssertFalse(try XCTUnwrap(store) === HTTPCookieStorage.shared)
    }
}
