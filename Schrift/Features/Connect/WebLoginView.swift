import SwiftUI
import UIKit
import WebKit

/// Hosts the server's OIDC login in a `WKWebView` and reports back once the flow
/// has returned to the authenticated app on the chosen server host.
///
/// Completion is evaluated on **both** `didCommit` and `didFinish` — not only on
/// a single final page load. The redirect chain is identical whether or not the
/// user has 2FA enabled (the IdP handles the OTP step internally, then issues the
/// usual `302 → /api/v1.0/callback/ → 302 → server root`), so the target URL is
/// correct in both cases. The problem a `didFinish`-only detector hit was that a
/// multi-step 2FA sign-in, together with the docs SPA's immediate client-side
/// `/` → `/home/` redirect, can supersede or drop the final full page-load event
/// — leaving the sheet stuck open even though the user is logged in. A cross-site
/// navigation back to the server host always *commits*, so keying off `didCommit`
/// as well makes detection robust to that timing without changing which URL we
/// accept. Detection stays bound to the exact `serverHost`, and the view model's
/// native `GET /users/me/` confirmation still rejects any false positive.
struct WebLoginView: UIViewRepresentable {
    /// The server the login is for: its authentication page is loaded, and only cookies that
    /// apply to it are handed over.
    let serverURL: URL
    /// Called on the main actor just before the login's cookies are written
    /// into the shared storage (PR13a review W1): the session store stops every
    /// request bound to the previous session before the new cookies exist, and
    /// returns the token that lets this login — and only this login — end its
    /// own switch.
    let onCookiesWillChange: @MainActor () -> SignInGenerationClock.Token
    /// The view went away before the cookies were captured: the login ends its switch and
    /// reports nothing.
    let onCookiesAbandoned: @MainActor (SignInGenerationClock.Token) -> Void
    /// The captured cookies, for the handover to write once it knows this login is still the
    /// latest; nil when the capture did not answer within the coordinator's timeout.
    let onLoginComplete: @MainActor (SignInGenerationClock.Token, [HTTPCookie]?) -> Void
    /// Where the login has got to (`WebLoginProgress`). The first sign-in sheet shows its
    /// spinner and its error from it; the silent re-login uses it to decide when to stop waiting
    /// and hand over to the sheet, since a hidden login form can never be filled in.
    var onProgress: (@MainActor (WebLoginProgress) -> Void)? = nil
    /// The person tapped a link to another app: the sheet asks before opening it. Called with nil
    /// when the page it was tapped on is leaving, so its question goes too. No callback for the
    /// hidden silent re-login, which nobody can tap.
    var onAppLinkTap: (@MainActor (AppLinkRequest?) -> Void)? = nil

    func makeUIView(context: Context) -> WKWebView {
        let webView = makeLoginWebView()
        webView.navigationDelegate = context.coordinator
        if onAppLinkTap != nil { context.coordinator.watchLinkTaps(in: webView) }
        webView.load(URLRequest(url: authenticationURL(server: serverURL)))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {}

    /// A login view leaving mid-redirect (a sign-out, a dismissed sheet) must not keep writing
    /// cookies or site data into the store behind it, nor leave its switch holding the clock.
    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.stopLoading()
        // A callback still on its way must not report on the page that replaced this one.
        uiView.navigationDelegate = nil
        uiView.configuration.userContentController.removeAllScriptMessageHandlers()
        coordinator.abandonCookieCapture()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            serverURL: serverURL, onLoginComplete: onLoginComplete, onProgress: onProgress,
            onCookiesWillChange: onCookiesWillChange, onCookiesAbandoned: onCookiesAbandoned,
            onAppLinkTap: onAppLinkTap)
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private let serverHost: String
        private let onLoginComplete: @MainActor (SignInGenerationClock.Token, [HTTPCookie]?) -> Void
        private let onProgress: (@MainActor (WebLoginProgress) -> Void)?
        private let onCookiesWillChange: @MainActor () -> SignInGenerationClock.Token
        private let onCookiesAbandoned: @MainActor (SignInGenerationClock.Token) -> Void
        /// Reads the web view's cookies and hands them to `completion` on the main actor. It
        /// writes nothing: the handover writes them into the shared storage only if this login
        /// is still the latest. Injected as a seam so tests can drive completion without a live
        /// WebKit cookie store.
        private let captureCookies: @MainActor (_ completion: @escaping @MainActor ([HTTPCookie]) -> Void) -> Void
        /// How long the capture may take before the login is reported failed: a callback that
        /// never comes must not hold the clock (and every later sign-in and save) forever.
        private let cookieCaptureTimeout: Duration
        /// Whether the app is currently active; a timeout firing while backgrounded/inactive
        /// restarts instead of failing a login that was merely suspended.
        private let isAppActive: @MainActor () -> Bool
        private let onAppLinkTap: (@MainActor (AppLinkRequest?) -> Void)?
        /// A new page is on its way: a tap still arriving is from the page it replaces.
        private var isLeavingPage = false
        /// Whether a page has been shown. Before one has, a load that ends leaves an empty sheet.
        private var hasCommittedPage = false
        /// Latches the one-shot completion so the several navigation callbacks a
        /// single login produces report back exactly once.
        private var didComplete = false
        /// This login's switch while its cookie capture is outstanding; cleared by whichever of
        /// the capture, its timeout or the view's dismantling comes first, so only one reports.
        private var pendingToken: SignInGenerationClock.Token?
        private var captureTimeout: Task<Void, any Error>?

        init(
            serverURL: URL,
            onLoginComplete: @escaping @MainActor (SignInGenerationClock.Token, [HTTPCookie]?) -> Void,
            onProgress: (@MainActor (WebLoginProgress) -> Void)? = nil,
            onCookiesWillChange: @escaping @MainActor () -> SignInGenerationClock.Token,
            onCookiesAbandoned: @escaping @MainActor (SignInGenerationClock.Token) -> Void,
            captureCookies: @escaping @MainActor (_ completion: @escaping @MainActor ([HTTPCookie]) -> Void) -> Void = {
                WKWebsiteDataStore.default().httpCookieStore.getAllCookies($0)
            },
            cookieCaptureTimeout: Duration = .seconds(5),
            isAppActive: @escaping @MainActor () -> Bool = { UIApplication.shared.applicationState == .active },
            onAppLinkTap: (@MainActor (AppLinkRequest?) -> Void)? = nil
        ) {
            self.serverHost = serverURL.host ?? ""
            self.onLoginComplete = onLoginComplete
            self.onProgress = onProgress
            self.onCookiesWillChange = onCookiesWillChange
            self.onCookiesAbandoned = onCookiesAbandoned
            self.captureCookies = captureCookies
            self.cookieCaptureTimeout = cookieCaptureTimeout
            self.isAppActive = isAppActive
            self.onAppLinkTap = onAppLinkTap
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            handleNavigationStarted()
        }

        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
            (webView as? LoginWebView)?.drawsPageBackground = true
            handlePageShown()
            handleNavigation(to: webView.url)
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            handleFinishedNavigation(to: webView.url)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleFailedNavigation(error: error, isStillLoading: webView.isLoading)
        }

        func webView(
            _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error
        ) {
            handleFailedNavigation(error: error, isStillLoading: webView.isLoading)
        }

        /// A new load began — a redirect target, a self-submitting form, the SPA moving on — so
        /// whatever page last looked stopped was not the end of the chain.
        func handleNavigationStarted() {
            isLeavingPage = true
            onAppLinkTap?(nil)
            report(.navigating)
        }

        func handlePageShown() {
            isLeavingPage = false
            hasCommittedPage = true
        }

        /// iOS ended the page's process, usually while another app was in front. WebKit reports no
        /// failed load for it, only this, and the sheet would stay blank.
        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            (webView as? LoginWebView)?.drawsPageBackground = false
            handlePageLost()
        }

        func handlePageLost() {
            isLeavingPage = false
            hasCommittedPage = false
            onAppLinkTap?(nil)
            report(.failed)
        }

        /// A load failed. One navigation merely *superseded* by the next (cancelled, or a frame
        /// load interrupted by a policy change) is not a stop while the next is loading. With
        /// nothing loading after it, the page already shown stays, or there is none to show.
        func handleFailedNavigation(error: Error, isStillLoading: Bool) {
            if !isStillLoading { isLeavingPage = false }
            guard isSupersededNavigationError(error) else { return report(.failed) }
            guard !isStillLoading else { return }
            report(hasCommittedPage ? .stopped : .failed)
        }

        // MARK: - Links to other apps

        func webView(
            _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            // A download has nowhere to go here, and allowing one would load the file over the page.
            decisionHandler(
                !navigationAction.shouldPerformDownload && staysInLoginPage(navigationAction.request.url)
                    ? .allow : .cancel)
        }

        /// Reports the person's own taps on links. A navigation cannot say that: a script's
        /// `link.click()`, and a redirect from a tapped web link, are both `.linkActivated`.
        func watchLinkTaps(in webView: WKWebView) {
            let content = webView.configuration.userContentController
            content.addUserScript(
                WKUserScript(
                    source: Self.linkTapScript, injectionTime: .atDocumentStart, forMainFrameOnly: true,
                    in: Self.linkTapWorld))
            content.add(self, contentWorld: Self.linkTapWorld, name: Self.linkTapMessage)
        }

        /// Its own world, so the page's scripts can neither post the message nor change the listener.
        static let linkTapWorld = WKContentWorld.world(name: "SchriftLinkTap")
        static let linkTapMessage = "linkTap"
        /// `isTrusted` is false for every click a script makes. The address is read before the
        /// page's own handlers run, and used only if none of them cancelled the click.
        static let linkTapScript = """
            window.addEventListener('click', event => {
              if (!event.isTrusted) return;
              const link = event.composedPath().find(node => node.matches && node.matches('a[href], area[href]'));
              if (!link) return;
              const address = link.href;
              setTimeout(() => {
                if (!event.defaultPrevented) window.webkit.messageHandlers.linkTap.postMessage(address);
              });
            }, true);
            """

        func userContentController(
            _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
        ) {
            let host = message.frameInfo.securityOrigin.host
            // A page in another process can report its tap after the next page has replaced it.
            // WebKit keeps an IPv6 address's brackets; `URL.host` drops them.
            guard message.frameInfo.isMainFrame,
                message.webView?.url?.host == host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")),
                let address = message.body as? String
            else { return }
            handleLinkTap(address, onPageOf: host)
        }

        func handleLinkTap(_ address: String, onPageOf host: String) {
            guard !didComplete, !isLeavingPage, isAppActive(), !host.isEmpty, let url = URL(string: address),
                opensInAnotherApp(url)
            else { return }
            onAppLinkTap?(AppLinkRequest(url: url, pageHost: host))
        }

        /// A page finished loading. On the server host this is the same completion check as
        /// `didCommit`; anywhere else the chain has come to rest on a page of its own — an OIDC
        /// redirect chain is server-side 302s, which finish only at their destination — so it
        /// is reported as stopped. (A `form_post` IdP page that submits itself also finishes
        /// first; the silent re-login gives such a page a short grace before acting on this.)
        /// A server-host page that is not a completion — an `/api/v1.0/` error page, or the 404 of
        /// a host that is no Docs server — is `.deadEnd`.
        func handleFinishedNavigation(to url: URL?) {
            handleNavigation(to: url)
            guard let url else { return }
            report(url.host?.caseInsensitiveCompare(serverHost) == .orderedSame ? .deadEnd : .stopped)
        }

        /// Nothing is reported once the login has reached the server: what the signed-in web app
        /// does next is not part of the login.
        private func report(_ progress: WebLoginProgress) {
            guard !didComplete else { return }
            onProgress?(progress)
        }

        /// Shared completion core for every observed navigation event. Completes
        /// the login the first time the web view reaches the app on `serverHost`
        /// (a non-API path); ignored on the IdP host and on `/api/v1.0/*` hops.
        func handleNavigation(to url: URL?) {
            guard !didComplete,
                let url,
                isLoginNavigationComplete(url: url, serverHost: serverHost)
            else { return }
            // Reported before the asynchronous cookie capture, so nothing waiting on this login
            // can give up on it in the gap between arriving and confirming.
            onProgress?(.reachedServer)
            didComplete = true
            onAppLinkTap?(nil)
            // Before the cookie write, never after it (W1). The token is this login's alone:
            // only it may end the switch announced here.
            pendingToken = onCookiesWillChange()
            // Capture `self` strongly so a coordinator released without `dismantleUIView` still
            // releases its switch on timeout; finishing or abandoning clears the task.
            captureTimeout = Task {
                repeat {
                    try await Task.sleep(for: self.cookieCaptureTimeout)
                } while !self.isAppActive()
                self.finishCookieCapture(nil)
            }
            captureCookies { [weak self] cookies in
                self?.finishCookieCapture(cookies)
            }
        }

        private func finishCookieCapture(_ cookies: [HTTPCookie]?) {
            guard let token = pendingToken else { return }
            pendingToken = nil
            captureTimeout?.cancel()
            captureTimeout = nil
            onLoginComplete(token, cookies)
        }

        /// The view is going away: a capture still outstanding ends its switch, and its late
        /// callback (if WebKit ever sends one) reports nothing.
        func abandonCookieCapture() {
            guard let token = pendingToken else { return }
            pendingToken = nil
            captureTimeout?.cancel()
            captureTimeout = nil
            onCookiesAbandoned(token)
        }
    }
}

/// Creates the web view that hosts the login. Debug builds make it inspectable, so a login
/// page's JavaScript errors (the llun.social `/auth/signin` crash, say) can be read from
/// Safari > Develop; Release and TestFlight builds never are, so an attached inspector cannot
/// see the login page.
@MainActor
func makeLoginWebView() -> WKWebView {
    let webView = LoginWebView()
    webView.drawsPageBackground = false
    #if DEBUG
        webView.isInspectable = true
    #endif
    return webView
}

/// On the Mac, UIKit's keyboard focus system takes Tab (and Shift-Tab) before WebKit sees it,
/// so Tab never moved between the login form's fields. Key commands that outrank the system
/// behaviour hand Tab back to the page, which moves focus in its own tab order.
///
/// It is see-through until its first page commits, so the sheet's own surface shows instead of a
/// white slab in dark mode and on Paper and Mist. From then on it is opaque again: a page that sets
/// no background must not be dark text on a dark sheet.
final class LoginWebView: WKWebView {
    var drawsPageBackground = true {
        didSet {
            guard drawsPageBackground != oldValue else { return }
            isOpaque = drawsPageBackground
            backgroundColor = drawsPageBackground ? .white : .clear
        }
    }

    #if targetEnvironment(macCatalyst)
        override var keyCommands: [UIKeyCommand]? {
            let next = UIKeyCommand(input: "\t", modifierFlags: [], action: #selector(focusNextField))
            let previous = UIKeyCommand(input: "\t", modifierFlags: .shift, action: #selector(focusPreviousField))
            for command in [next, previous] { command.wantsPriorityOverSystemBehavior = true }
            return (super.keyCommands ?? []) + [next, previous]
        }

        @objc private func focusNextField() { evaluateJavaScript(Self.focusStepScript(forward: true)) }
        @objc private func focusPreviousField() { evaluateJavaScript(Self.focusStepScript(forward: false)) }
    #endif

    /// Moves focus to the next (or previous) focusable element, wrapping, in tab order: positive
    /// `tabIndex` first, then document order.
    /// shortcut: the top document only, not into iframes; upgrade if an IdP's form sits in one.
    static func focusStepScript(forward: Bool) -> String {
        """
        (() => {
          const items = [...document.querySelectorAll('input, select, textarea, button, a[href], [tabindex]')]
            .filter(e => !e.matches(':disabled') && e.type !== 'hidden' && !e.closest('[inert]'))
            .filter(e => e.tabIndex >= 0 && e.checkVisibility({ visibilityProperty: true }))
            .map((e, i) => ({ e, i }))
            .sort((a, b) => (a.e.tabIndex || 1e9) - (b.e.tabIndex || 1e9) || a.i - b.i)
            .map(x => x.e);
          if (!items.length) return;
          const at = items.indexOf(document.activeElement);
          const step = \(forward ? 1 : -1);
          const next = at < 0 ? (step > 0 ? 0 : items.length - 1) : (at + step + items.length) % items.length;
          items[next].focus();
        })()
        """
    }
}

/// The login sheets on the Mac: the default form sheet cut an IdP page off above its Sign in
/// button, so it takes the page size (most of the window). iPhone and iPad keep theirs.
extension View {
    @ViewBuilder func webLoginSheetSizing() -> some View {
        #if targetEnvironment(macCatalyst)
            presentationSizing(.page)
        #else
            self
        #endif
    }
}

/// How far a `WebLoginView` login has got, for a caller that cannot watch the page.
enum WebLoginProgress: Equatable, Sendable {
    /// A load began; any earlier stop was not the end of the chain.
    case navigating
    /// The chain came to rest short of the signed-in app: a page off the server host finished
    /// loading (an IdP login form, or a `form_post` page about to submit itself).
    case stopped
    /// A load failed for a reason other than being superseded — a host that does not resolve, a
    /// server that refuses the connection. Nothing moves this chain on by itself.
    case failed
    /// The server answered the login itself with a page: an error, or no Docs server at all. The
    /// silent re-login leaves it to its timeout.
    case deadEnd
    /// The web view is back on the server, signed in. The cookie hand-off and the completion
    /// callback follow.
    case reachedServer
}

/// A navigation that failed only because another replaced it: `NSURLErrorCancelled`, or WebKit's
/// "frame load interrupted" (102) — what a redirect or a download-policy decision produces.
func isSupersededNavigationError(_ error: Error) -> Bool {
    let error = error as NSError
    if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return true }
    return error.domain == "WebKitErrorDomain" && error.code == 102
}

/// Schemes the login page loads itself.
private let loginPageSchemes: Set<String> = ["http", "https", "about", "blob", "data"]
/// Schemes that run a script, reach a file, a file server or another computer, install an app or
/// change the device's settings: refused everywhere. No list has them all, so the person is asked
/// about any other.
private let refusedLinkSchemes: Set<String> = [
    "javascript", "applescript", "file", "shareddocuments", "ftp", "ftps", "sftp", "smb", "cifs", "afp", "nfs",
    "nwnode", "dav", "davs", "webdav", "webdavs", "ssh", "telnet", "vnc", "rdp", "x-man-page", "itms",
    "itmss", "itms-apps", "itms-appss", "itms-beta", "itms-services", "macappstore", "macappstores", "prefs",
    "app-prefs", "x-apple.systempreferences", "app-settings", "settings-navigation", "shortcuts",
    "shortcuts-production", "workflow", "ipp", "ipps", "daap",
]

/// A tapped link to another app, waiting for the person's yes. A page can lay such a link under
/// any button, so the tap alone does not say they meant it.
struct AppLinkRequest: Equatable {
    let url: URL
    /// The host of the page the link is on, which may not be the Docs server's.
    let pageHost: String
}

/// Whether the login web view may load `url`. Any other scheme is refused there, however the
/// navigation began.
func staysInLoginPage(_ url: URL?) -> Bool {
    url?.scheme.map { loginPageSchemes.contains($0.lowercased()) } ?? false
}

/// Whether a link the person tapped belongs to another app (`mailto:`, `otpauth:`).
func opensInAnotherApp(_ url: URL) -> Bool {
    guard let scheme = url.scheme?.lowercased() else { return false }
    return !loginPageSchemes.contains(scheme) && !refusedLinkSchemes.contains(scheme)
}
