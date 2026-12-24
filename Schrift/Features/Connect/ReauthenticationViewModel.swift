import Foundation

/// Drives the re-login sheet RootView presents when the server session dies
/// (any request 401s → `SessionStore.needsReauthentication`). Mirrors
/// `ConnectViewModel.handleLoginComplete`: forget whose session this was, confirm
/// the fresh cookies with `GET users/me/`, then `signIn` — which re-persists the
/// session cookies to the Keychain and clears the flag, dismissing the sheet.
///
/// The forget comes first because only it is unconditional; the sheet may have been
/// answered by a different account, and everything after the confirmation is skipped
/// when that one request fails.
@MainActor
@Observable
final class ReauthenticationViewModel {
    var isConfirming = false
    var errorKey: L10nKey?
    /// The sign-in page is loading: the sheet shows a spinner until it comes to rest.
    private(set) var isLoadingLoginPage = false
    /// The start page this sheet is on. "Try again" moves it on, which loads the same start URL
    /// again in a fresh web view (`ReauthenticationSheetView`'s `.id`).
    private(set) var loadAttempt = 0

    let serverURL: URL
    let sessionStore: SessionStore
    /// The re-authentication attempt this view model was built for; a cancelled or superseded
    /// sheet must not mutate `sessionStore` or show an error.
    private let attempt: Int
    /// Not private: a test proves the production default confirms on a private cookie store.
    let apiClientFactory: (URL, [HTTPCookie]) -> DocsAPIClient

    private var isCurrentAttempt: Bool {
        sessionStore.needsReauthentication && sessionStore.reauthenticationAttempt == attempt
    }

    init(
        serverURL: URL,
        sessionStore: SessionStore,
        // Deliberately no onSessionExpired hook: a still-401 confirmation shows the inline
        // error below instead of re-poking the reauthentication flag mid-flow. Its own cookie
        // store keeps a stale confirmation's `Set-Cookie` out of the shared one.
        apiClientFactory: @escaping (URL, [HTTPCookie]) -> DocsAPIClient = DocsAPIClient.confirmation(
            serverURL:cookies:)
    ) {
        self.serverURL = serverURL
        self.sessionStore = sessionStore
        self.attempt = sessionStore.reauthenticationAttempt
        self.apiClientFactory = apiClientFactory
    }

    /// Every error this sheet shows is retried by starting the login afresh. A failed confirmation
    /// needs it too: that web view has reported its one completion, so signing in there again does
    /// nothing.
    var canRetryLoginPage: Bool {
        errorKey == .connect_error_login_page_failed || errorKey == .reauth_error_sign_in_failed
    }

    /// The hosted login's own progress, read as `ConnectViewModel.loginDidProgress` reads it. A
    /// page that fails to load — a server that is down — never reaches the signed-in app, so the
    /// sheet says so instead of sitting on nothing.
    func loginDidProgress(_ progress: WebLoginProgress) {
        guard isCurrentAttempt else { return }
        switch progress {
        case .navigating:
            isLoadingLoginPage = true
            errorKey = nil
        case .stopped:
            isLoadingLoginPage = false
        case .reachedServer:
            isLoadingLoginPage = false
            errorKey = nil
        case .failed, .deadEnd:
            isLoadingLoginPage = false
            errorKey = .connect_error_login_page_failed
        }
    }

    /// "Try again": the same start URL, loaded afresh. Nothing about whose session this is
    /// changes — the web view's store, the login host and the cookie capture are untouched.
    func retryLoginPage() {
        guard isCurrentAttempt else { return }
        isLoadingLoginPage = true
        errorKey = nil
        loadAttempt += 1
    }

    /// The web login is about to write its cookies (PR13a review W1). The returned token is
    /// this login's alone, so its handover can end only the switch it announced.
    func cookiesWillChange() -> SignInGenerationClock.Token {
        guard isCurrentAttempt, sessionStore.isAuthenticated, !sessionStore.isSigningOut else {
            return .stale
        }
        return sessionStore.noteSessionCookiesWillChange()
    }

    /// Ends an abandoned capture's switch and restores pre-switch flags when this login was
    /// still the pending one.
    @discardableResult
    func abandonCookieCapture(_ token: SignInGenerationClock.Token) -> Bool {
        sessionStore.abandonSessionCookiesChange(token)
    }

    /// Whether this login signed the session back in. False without an error when a sign-out
    /// is under way or the session changed hands while the confirmation was on the wire (a
    /// sign-out, another login): this login is stale and must not undo that. `cookies` is nil
    /// when the web view's cookie capture never answered, which fails like a confirmation.
    @discardableResult
    func handleLoginComplete(token: SignInGenerationClock.Token, cookies: [HTTPCookie]?) async -> Bool {
        guard sessionStore.isAuthenticated, !sessionStore.isSigningOut else {
            sessionStore.discardStaleLoginCookies(token)
            return false
        }
        guard isCurrentAttempt else {
            sessionStore.abandonSessionCookiesChange(token)
            return false
        }
        guard let cookies else {
            // Superseded by a later login already: stale, not failed.
            if sessionStore.abandonSessionCookiesChange(token) { errorKey = .reauth_error_sign_in_failed }
            return false
        }
        // Before the confirmation, not after it. This puts the login's cookies in the shared
        // storage, so whoever was signed in a moment ago may no longer be whose session this
        // is — and the confirmation below can fail, leaving a perfectly valid session that
        // never 401s again to correct it. Superseded by a later login, it writes and forgets
        // nothing, and this login is stale. See `noteSessionCookiesReplaced`.
        guard sessionStore.noteSessionCookiesReplaced(token, cookies: cookies, for: serverURL) else { return false }
        let generation = sessionStore.signInGeneration
        // A later login's cookie write moves the clock without moving `signInGeneration`, so the
        // generation alone cannot tell this confirmation its cookies are gone. Captured after this
        // flow's own handover, the last move it owns.
        let isCurrent = sessionStore.generationClock.isCurrent()
        isConfirming = true
        errorKey = nil
        defer { isConfirming = false }

        // Checked before the confirmation and after it, failed or not: a sign-out, a cancelled
        // sheet, or another login meanwhile makes this login stale, and a stale one sends nothing
        // and shows no error.
        func isStale() -> Bool {
            !sessionStore.isAuthenticated || sessionStore.isSigningOut
                || !isCurrentAttempt
                || sessionStore.signInGeneration != generation || !isCurrent()
        }
        guard !isStale() else { return false }
        let handover = sessionStore.sessionCookies(for: serverURL)
        let client = apiClientFactory(serverURL, handover)
        do {
            let userID = try await client.confirmSession()
            let cookies = await client.confirmationCookies()
            if isStale() { return false }
            // Only a current confirmation may install its own `Set-Cookie`: a stale one's
            // belongs to a session a later login has already replaced.
            sessionStore.installConfirmationCookies(cookies, replacing: handover, for: serverURL)
            try sessionStore.signIn(serverURL: serverURL, userID: userID)
            return true
        } catch {
            if isStale() { return false }
            errorKey = .reauth_error_sign_in_failed
            return false
        }
    }
}
