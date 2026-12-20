import Foundation

@MainActor
@Observable
final class ConnectViewModel {
    var serverURLInput: String = ""
    var isPresentingWebLogin = false
    var isSigningIn = false
    /// The login sheet's page is loading: it shows a spinner until the page comes to rest.
    var isLoadingLoginPage = false
    var errorKey: L10nKey?
    private(set) var pendingServerURL: URL?

    let sessionStore: SessionStore
    let recentServers: RecentServersStore
    private let serverCapabilities: ServerCapabilityStore
    private let serverConfigStore: ServerConfigStore
    /// Not private: a test proves the production default confirms on a private cookie store.
    let apiClientFactory: (URL, [HTTPCookie]) -> DocsAPIClient
    private let pendingWebDataClear: () -> Task<Void, Never>?
    private var presentWebLoginTask: Task<Void, Never>?

    init(
        sessionStore: SessionStore,
        recentServers: RecentServersStore,
        serverCapabilities: ServerCapabilityStore = ServerCapabilityStore(),
        serverConfigStore: ServerConfigStore = ServerConfigStore(),
        // Its own cookie store keeps a stale confirmation's `Set-Cookie` out of the shared one.
        apiClientFactory: @escaping (URL, [HTTPCookie]) -> DocsAPIClient = DocsAPIClient.confirmation(
            serverURL:cookies:),
        pendingWebDataClear: @escaping () -> Task<Void, Never>? = { pendingWebLoginDataClear }
    ) {
        self.pendingWebDataClear = pendingWebDataClear
        self.sessionStore = sessionStore
        self.recentServers = recentServers
        self.serverCapabilities = serverCapabilities
        self.serverConfigStore = serverConfigStore
        self.apiClientFactory = apiClientFactory
    }

    /// The Sign in button and Return in the server field. A sign-in already confirming, or a
    /// login sheet already open, ignores it: Return must not restart either.
    func startSignIn() {
        guard !isSigningIn, !isPresentingWebLogin else { return }
        presentWebLoginTask?.cancel()
        guard let url = normalizedServerURL(from: serverURLInput) else {
            errorKey = .connect_error_invalid_server
            return
        }
        errorKey = nil
        pendingServerURL = url
        presentWebLogin()
    }

    func selectRecentServer(_ url: URL) {
        errorKey = nil
        pendingServerURL = url
        presentWebLogin()
    }

    /// The login sheet's Cancel, and the swipe-down SwiftUI allows (it clears
    /// `isPresentingWebLogin` itself). The login is over: the dismantled `WebLoginView` abandons
    /// any cookie capture it still held, so a page that reports back afterwards writes, confirms
    /// and signs in nothing.
    func cancelWebLogin() {
        isPresentingWebLogin = false
        isLoadingLoginPage = false
    }

    /// The hosted login's own progress. A page that fails to load — a mistyped host, a server
    /// that is down — never reaches the signed-in app, so the sheet says so instead of sitting
    /// on nothing. A new load clears it, which is the retry.
    func webLoginDidProgress(_ progress: WebLoginProgress) {
        // A page that reports back after the sheet closed is no longer anyone's error.
        guard isPresentingWebLogin else { return }
        switch progress {
        case .navigating:
            isLoadingLoginPage = true
            errorKey = nil
        case .stopped:
            isLoadingLoginPage = false
        case .failed:
            isLoadingLoginPage = false
            errorKey = .connect_error_login_page_failed
        case .reachedServer:
            isLoadingLoginPage = false
        }
    }

    /// After every wipe of the web view's store still under way (a sign-out a moment ago, and
    /// any chained behind it); a later tap replaces an earlier wait.
    private func presentWebLogin() {
        presentWebLoginTask?.cancel()
        guard pendingWebDataClear() != nil else {
            isPresentingWebLogin = true
            return
        }
        presentWebLoginTask = Task {
            var awaited: Task<Void, Never>?
            while let clear = pendingWebDataClear(), clear != awaited {
                awaited = clear
                await clear.value
            }
            guard !Task.isCancelled else { return }
            isPresentingWebLogin = true
        }
    }

    /// The web login is about to write its cookies (PR13a review W1). The returned token is
    /// this login's alone, so its handover can end only the switch it announced.
    func cookiesWillChange() -> SignInGenerationClock.Token {
        sessionStore.noteSessionCookiesWillChange()
    }

    func abandonCookieCapture(_ token: SignInGenerationClock.Token) {
        sessionStore.abandonSessionCookiesChange(token)
    }

    /// `serverURL` is the server the login sheet was opened for, not `pendingServerURL` read later.
    /// `cookies` is nil when the web view's cookie capture never answered.
    func handleLoginComplete(token: SignInGenerationClock.Token, cookies: [HTTPCookie]?, serverURL: URL) async {
        guard let cookies else {
            // Release the clock and fail as any sign-in does — unless a later login already
            // superseded this one, which then owns the sheet.
            guard sessionStore.abandonSessionCookiesChange(token) else { return }
            isPresentingWebLogin = false
            errorKey = .connect_error_sign_in_failed
            return
        }
        // The same handover the re-login sheet makes: this login's cookies go live in the shared
        // storage, whatever the confirmation below does. A sign-out has normally emptied the
        // identity stores long before anyone reaches this screen, so there is usually nothing to
        // forget — but the rule belongs to the cookie handover, not to whichever path happened to
        // precede it. Superseded by a later login, it writes and forgets nothing, and this login
        // does nothing more. See `SessionStore.noteSessionCookiesReplaced`.
        guard sessionStore.noteSessionCookiesReplaced(token, cookies: cookies, for: serverURL) else { return }
        isPresentingWebLogin = false
        // A later login's cookie write moves the clock without moving `signInGeneration`, so the
        // generation alone cannot tell this confirmation its cookies are gone. Captured after this
        // flow's own handover, the last move it owns.
        let isCurrent = sessionStore.generationClock.isCurrent()
        // Overtaken already (a later login is writing its cookies): send nothing.
        guard isCurrent() else { return }

        isSigningIn = true
        errorKey = nil
        defer { isSigningIn = false }

        let handover = sessionStore.sessionCookies(for: serverURL)
        let client = apiClientFactory(serverURL, handover)
        do {
            let userID = try await client.confirmSession()
            // A later login's cookies are live now: this answer is about the session they
            // replaced, so it must not sign in, remember or snapshot anything.
            guard isCurrent() else { return }
            // Read the confirming answer's cookies before `config/`: its `Set-Cookie`, whatever its
            // status (200, 401, 302, 5xx), lands in the same private store and must not reach the shared one.
            let cookies = await client.confirmationCookies()
            // Schrift supports only Docs 6+ servers, so learn the capability before signing in:
            // a pre-Docs 6 server is refused here rather than failing request by request later.
            // A fetch that proves nothing (offline, 5xx, undecodable) is *unknown*, never
            // legacy — it signs in normally and the launch gate re-checks next time.
            let configResult = await fetchServerConfig(client)
            // The last await: everything below, up to `signIn`, runs with this login current.
            guard isCurrent() else { return }
            let capability = serverCapability(from: configResult)
            if let origin = siteOrigin(for: serverURL) {
                // Keep the whole config, not just the capability: the native editor's offline
                // create needs the collaboration org, and RootView's hook only fills it later.
                if case .success(let config) = configResult {
                    serverConfigStore.remember(config, forServerOrigin: origin)
                }
                // An answer that proves nothing also clears a stale cached legacy: the user just
                // proved the server answers, so the launch gate must not block them on old news.
                if let capability {
                    serverCapabilities.record(capability, forServerOrigin: origin)
                } else {
                    serverCapabilities.clear(forServerOrigin: origin)
                }
            }
            // Refused exactly as a failed confirmation leaves things: no sign-in, the error
            // shown, and the handed-over cookies left unpersisted in the shared storage (only
            // `signIn` writes them to the Keychain), so a retry can reuse the IdP's session.
            guard capability != .legacy else {
                errorKey = .server_unsupported
                return
            }
            // Only a current confirmation may install its own `Set-Cookie`: a stale one's
            // belongs to a session a later login has already replaced.
            sessionStore.installConfirmationCookies(cookies, replacing: handover, for: serverURL)
            try sessionStore.signIn(serverURL: serverURL, userID: userID)
            recentServers.addServer(serverURL)
        } catch {
            guard isCurrent() else { return }
            errorKey = .connect_error_sign_in_failed
        }
    }

    /// The config fetch as a value, so a failure is *unknown* rather than a failed sign-in.
    private func fetchServerConfig(_ client: DocsAPIClient) async -> Result<ServerConfig, any Error> {
        do {
            return .success(try await client.serverConfig())
        } catch {
            return .failure(error)
        }
    }
}
