import WebKit
import XCTest

@testable import Schrift
@testable import SchriftCore

/// Tests the `WebLoginView.Coordinator` completion logic in isolation from
/// WebKit by driving its navigation-observation core (`handleNavigation(to:)`)
/// directly and injecting the cookie read as a closure seam.
///
/// These lock in the fix for the 2FA sign-in bug: completion must be reported as
/// soon as *any* observed navigation returns to the chosen server host on a
/// non-API path (a `didCommit` OR a `didFinish`), not only on a single final
/// full page load — which a multi-step 2FA / SPA-redirect flow can drop, leaving
/// the login sheet stuck open.
@MainActor
final class WebLoginCoordinatorTests: XCTestCase {
    private func makeCoordinator(
        serverURL: URL = URL(string: "https://docs.llun.dev")!,
        onProgress: (@MainActor (WebLoginProgress) -> Void)? = nil,
        isAppActive: @escaping @MainActor () -> Bool = { true },
        onAppLinkTap: (@MainActor (AppLinkRequest?) -> Void)? = nil,
        onLoginComplete: @escaping @MainActor (SignInGenerationClock.Token) -> Void
    ) -> WebLoginView.Coordinator {
        WebLoginView.Coordinator(
            serverURL: serverURL,
            onLoginComplete: { token, _ in onLoginComplete(token) },
            onProgress: onProgress,
            onCookiesWillChange: { SignInGenerationClock.Token(sequence: 0) },
            onCookiesAbandoned: { _ in },
            // Skip the live WebKit cookie store; just run the completion.
            captureCookies: { completion in Task { @MainActor in completion([]) } },
            isAppActive: isAppActive,
            onAppLinkTap: onAppLinkTap
        )
    }

    /// PR13a review W1: the session store hears of the cookie change before
    /// the cookies are written, never after.
    func testTheCookieChangeIsAnnouncedBeforeTheCookiesAreWritten() async {
        var events: [String] = []
        let token = SignInGenerationClock.Token(sequence: 0)
        var completedWith: SignInGenerationClock.Token?
        let coordinator = WebLoginView.Coordinator(
            serverURL: URL(string: "https://docs.llun.dev")!, onLoginComplete: { token, _ in completedWith = token },
            onCookiesWillChange: {
                events.append("willChange")
                return token
            },
            onCookiesAbandoned: { _ in },
            captureCookies: { completion in
                events.append("write")
                Task { @MainActor in completion([]) }
            })
        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))
        await waitUntil { completedWith != nil }
        XCTAssertEqual(events, ["willChange", "write"])
        XCTAssertEqual(completedWith, token, "the login's own token reaches its completion")
    }

    /// A login view dismissed while WebKit is still reading its cookies must release the clock
    /// at once, or every later sign-in and save waits for a callback that may never come; one
    /// that does come afterwards reports nothing.
    func testDismantlingMidCaptureReleasesTheClockAndIgnoresALateCapture() async throws {
        let clock = SignInGenerationClock()
        var completed = false
        var capture: (@MainActor ([HTTPCookie]) -> Void)?
        let coordinator = WebLoginView.Coordinator(
            serverURL: URL(string: "https://docs.llun.dev")!, onLoginComplete: { _, _ in completed = true },
            onCookiesWillChange: { clock.beginSwitch() },
            onCookiesAbandoned: { clock.abandonSwitch($0) },
            captureCookies: { capture = $0 },
            cookieCaptureTimeout: .milliseconds(50))
        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))
        XCTAssertFalse(clock.isCurrent()(), "the switch holds the clock while the capture is outstanding")

        WebLoginView.dismantleUIView(makeLoginWebView(), coordinator: coordinator)

        XCTAssertTrue(clock.isCurrent()(), "the dismantled login released its switch")
        try XCTUnwrap(capture)([])
        await waitAndConfirmNever { completed }
    }

    /// `getAllCookies` can fail to answer at all: past the timeout the login completes with no
    /// cookies, which the view models report as a failed sign-in, and a late answer is ignored.
    func testAHungCaptureCompletesWithoutCookiesAfterTheTimeout() async throws {
        var completions: [[HTTPCookie]?] = []
        var capture: (@MainActor ([HTTPCookie]) -> Void)?
        let coordinator = WebLoginView.Coordinator(
            serverURL: URL(string: "https://docs.llun.dev")!,
            onLoginComplete: { _, cookies in completions.append(cookies) },
            onCookiesWillChange: { SignInGenerationClock.Token(sequence: 0) },
            onCookiesAbandoned: { _ in XCTFail("still mounted: not abandoned") },
            captureCookies: { capture = $0 },
            cookieCaptureTimeout: .milliseconds(50))
        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))

        await waitUntil { !completions.isEmpty }
        XCTAssertEqual(completions.count, 1)
        XCTAssertNil(try XCTUnwrap(completions.first))

        try XCTUnwrap(capture)([])
        WebLoginView.dismantleUIView(makeLoginWebView(), coordinator: coordinator)
        await waitAndConfirmNever { completions.count > 1 }
    }

    /// Time spent backgrounded or inactive must not fail a capture: when the timer fires while
    /// the app is not active it restarts, so cookies arriving on resume still succeed, and a
    /// truly hung capture only times out once active again.
    func testCaptureTimeoutRestartsWhileTheAppIsNotActive() async throws {
        var isActive = false
        var completions: [[HTTPCookie]?] = []
        var capture: (@MainActor ([HTTPCookie]) -> Void)?
        let coordinator = WebLoginView.Coordinator(
            serverURL: URL(string: "https://docs.llun.dev")!,
            onLoginComplete: { _, cookies in completions.append(cookies) },
            onCookiesWillChange: { SignInGenerationClock.Token(sequence: 1) },
            onCookiesAbandoned: { _ in XCTFail("still mounted: not abandoned") },
            captureCookies: { capture = $0 },
            cookieCaptureTimeout: .milliseconds(50),
            isAppActive: { isActive })
        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))

        // Well past the 50 ms timeout while inactive: timer restarts instead of failing.
        await waitAndConfirmNever(timeout: 0.25) { !completions.isEmpty }

        // Cookies arriving on resume still complete the login.
        let cookie = try XCTUnwrap(
            HTTPCookie(properties: [.domain: "docs.llun.dev", .path: "/", .name: "docs_sessionid", .value: "fake"]))
        isActive = true
        try XCTUnwrap(capture)([cookie])
        XCTAssertEqual(completions.count, 1)
        XCTAssertEqual(completions.first??.map(\.value), ["fake"])

        // And a hung capture that stays unanswered after becoming active does time out.
        isActive = false
        var hungCompletions: [[HTTPCookie]?] = []
        let hung = WebLoginView.Coordinator(
            serverURL: URL(string: "https://docs.llun.dev")!,
            onLoginComplete: { _, cookies in hungCompletions.append(cookies) },
            onCookiesWillChange: { SignInGenerationClock.Token(sequence: 2) },
            onCookiesAbandoned: { _ in },
            captureCookies: { _ in },
            cookieCaptureTimeout: .milliseconds(50),
            isAppActive: { isActive })
        hung.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))
        await waitAndConfirmNever(timeout: 0.2) { !hungCompletions.isEmpty }
        isActive = true
        await waitUntil { !hungCompletions.isEmpty }
        XCTAssertEqual(hungCompletions.count, 1)
        XCTAssertNil(try XCTUnwrap(hungCompletions.first))
    }

    /// If the coordinator is released without `dismantleUIView` while a capture is pending, the
    /// timeout task keeps it alive long enough to release the clock, then lets it deallocate.
    func testDroppingTheCoordinatorMidCaptureStillReleasesTheClockOnTimeout() async {
        let clock = SignInGenerationClock()
        var timedOut = false
        var coordinator: WebLoginView.Coordinator? = WebLoginView.Coordinator(
            serverURL: URL(string: "https://docs.llun.dev")!,
            onLoginComplete: { token, cookies in
                if cookies == nil {
                    clock.abandonSwitch(token)
                    timedOut = true
                }
            },
            onCookiesWillChange: { clock.beginSwitch() },
            onCookiesAbandoned: { clock.abandonSwitch($0) },
            captureCookies: { _ in },
            cookieCaptureTimeout: .milliseconds(50),
            isAppActive: { true })
        weak var weakCoordinator = coordinator

        coordinator?.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))
        XCTAssertFalse(clock.isCurrent()())
        coordinator = nil
        XCTAssertNotNil(weakCoordinator, "timeout task keeps coordinator alive while capture is pending")

        await waitUntil { timedOut }
        XCTAssertTrue(clock.isCurrent()(), "timeout released the switch even without dismantle")
        await waitUntil { weakCoordinator == nil }
    }

    func testCommittedNavigationBackToAppReportsCompletion() async {
        var completed = false
        let coordinator = makeCoordinator { _ in completed = true }

        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))

        await waitUntil { completed }
        XCTAssertTrue(completed)
    }

    func testLandingOnBareServerRootReportsCompletion() async {
        var completed = false
        let coordinator = makeCoordinator { _ in completed = true }

        // The docs backend's default LOGIN_REDIRECT_URL is the bare host with no
        // trailing slash (`https://docs.llun.dev`), whose path is "".
        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev"))

        await waitUntil { completed }
        XCTAssertTrue(completed)
    }

    func testNavigationStillOnIdentityProviderDoesNotComplete() async {
        var completed = false
        let coordinator = makeCoordinator { _ in completed = true }

        coordinator.handleNavigation(
            to: URL(string: "https://idp.example.com/realms/docs/login-actions/authenticate?execution=OTP"))

        await waitAndConfirmNever { completed }
        XCTAssertFalse(completed)
    }

    func testNavigationOnApiCallbackDoesNotComplete() async {
        var completed = false
        let coordinator = makeCoordinator { _ in completed = true }

        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/api/v1.0/callback/?code=abc&state=xyz"))

        await waitAndConfirmNever { completed }
        XCTAssertFalse(completed)
    }

    func testNilNavigationURLDoesNotComplete() async {
        var completed = false
        let coordinator = makeCoordinator { _ in completed = true }

        coordinator.handleNavigation(to: nil)

        await waitAndConfirmNever { completed }
        XCTAssertFalse(completed)
    }

    func testReportsCompletionOnlyOnceAcrossMultipleNavigations() async {
        var completionCount = 0
        let coordinator = makeCoordinator { _ in completionCount += 1 }

        // A real post-login landing fires both didCommit and didFinish (and the
        // SPA then client-redirects `/` -> `/home/`); completion must fire once.
        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/"))
        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))

        await waitUntil { completionCount >= 1 }
        await waitAndConfirmNever { completionCount > 1 }
        XCTAssertEqual(completionCount, 1)
    }

    // MARK: - Progress (what the silent re-login decides on)

    func testAPageFinishingOnTheIdentityProviderReportsStopped() {
        var progress: [WebLoginProgress] = []
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }) { _ in }

        coordinator.handleFinishedNavigation(to: URL(string: "https://idp.example.org/login"))

        XCTAssertEqual(progress, [.stopped])
    }

    func testAServerPageThatIsNotTheAppIsADeadEnd() {
        var progress: [WebLoginProgress] = []
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }) { _ in }

        coordinator.handleFinishedNavigation(to: URL(string: "https://docs.llun.dev/api/v1.0/authenticate/"))

        XCTAssertEqual(progress, [.deadEnd])
    }

    /// Reported synchronously and before the asynchronous cookie capture, so a waiting timer
    /// cannot give up on a login that has already arrived.
    func testReachingTheServerIsReportedBeforeCompletion() async {
        var progress: [WebLoginProgress] = []
        var progressAtCompletion: [WebLoginProgress]?
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }) { _ in progressAtCompletion = progress }

        coordinator.handleFinishedNavigation(to: URL(string: "https://docs.llun.dev/home/"))

        XCTAssertEqual(progress, [.reachedServer])
        await waitUntil { progressAtCompletion != nil }
        XCTAssertEqual(progressAtCompletion, [.reachedServer])
    }

    func testANewLoadReportsNavigating() {
        var progress: [WebLoginProgress] = []
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }) { _ in }

        coordinator.handleNavigationStarted()

        XCTAssertEqual(progress, [.navigating])
    }

    /// A failed load is not a stop: the page the user was shown is gone, and the first sign-in
    /// sheet has to say so rather than wait for a chain that will never move.
    func testAFailedLoadReportsFailed() {
        var progress: [WebLoginProgress] = []
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }) { _ in }

        coordinator.handleFailedNavigation(error: URLError(.notConnectedToInternet), isStillLoading: false)

        XCTAssertEqual(progress, [.failed])
    }

    /// A redirect or a self-submitting form cancels the load it replaces; that is the chain
    /// moving on, not stopping.
    func testALoadSupersededByAnotherIsNotAStop() {
        var progress: [WebLoginProgress] = []
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }) { _ in }

        coordinator.handleFailedNavigation(error: URLError(.cancelled), isStillLoading: true)
        coordinator.handleFailedNavigation(error: NSError(domain: "WebKitErrorDomain", code: 102), isStillLoading: true)

        XCTAssertEqual(progress, [])
    }

    /// Nothing replaced the load, so the spinner must not wait for one. Before any page was shown
    /// the sheet would be empty, which is a failure to say and to retry.
    func testACancelledLoadWithNothingAfterItEndsTheWait() {
        var progress: [WebLoginProgress] = []
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }) { _ in }

        coordinator.handleFailedNavigation(error: URLError(.cancelled), isStillLoading: false)
        XCTAssertEqual(progress, [.failed])

        coordinator.webView(WKWebView(), didCommit: nil)
        coordinator.handleFailedNavigation(
            error: NSError(domain: "WebKitErrorDomain", code: 102), isStillLoading: false)
        XCTAssertEqual(progress, [.failed, .stopped])
    }

    // MARK: - Links to other apps

    func testOnlyWebPagesLoadInTheLoginPageAndOnlyAppLinksOpenAnotherApp() throws {
        for address in [
            "https://idp.example.org/a", "HTTP://localhost:3000/", "about:blank", "Blob:x", "DATA:text/plain,hi",
        ] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertTrue(staysInLoginPage(url), address)
            XCTAssertFalse(opensInAnotherApp(url), address)
        }
        for address in ["mailto:help@example.org", "OTPAUTH://totp/Docs", "tel:+15550100"] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertFalse(staysInLoginPage(url), address)
            XCTAssertTrue(opensInAnotherApp(url), address)
        }
        for address in [
            "javascript:alert(1)", "JavaScript:void(0)", "FILE:///etc/hosts", "smb://host/share",
            "CIFS://host/share", "ssh://host", "shortcuts://run-shortcut?name=A", "itms-services://?a=b",
            "/relative",
        ] {
            let url = try XCTUnwrap(URL(string: address))
            XCTAssertFalse(staysInLoginPage(url), address)
            XCTAssertFalse(opensInAnotherApp(url), address)
        }
        XCTAssertFalse(staysInLoginPage(nil))
    }

    func testATappedAppLinkIsAskedAboutOnlyWhileTheLoginIsOnScreen() async throws {
        var isActive = true
        var asked: [AppLinkRequest?] = []
        let coordinator = makeCoordinator(isAppActive: { isActive }, onAppLinkTap: { asked.append($0) }) {
            _ in
        }

        let help = AppLinkRequest(
            url: try XCTUnwrap(URL(string: "mailto:help@example.org")), pageHost: "idp.example.org")
        coordinator.handleLinkTap("mailto:help@example.org", onPageOf: "idp.example.org")
        coordinator.handleLinkTap("https://idp.example.org/", onPageOf: "idp.example.org")
        coordinator.handleLinkTap("javascript:alert(1)", onPageOf: "idp.example.org")
        coordinator.handleLinkTap("mailto:help@example.org", onPageOf: "")
        XCTAssertEqual(asked, [help])

        isActive = false
        coordinator.handleLinkTap("mailto:late@example.org", onPageOf: "idp.example.org")
        isActive = true
        coordinator.handleNavigation(to: URL(string: "https://docs.llun.dev/home/"))
        coordinator.handleLinkTap("mailto:later@example.org", onPageOf: "idp.example.org")
        // The finished login withdraws the question, and nothing asks another.
        XCTAssertEqual(asked, [help, nil])
    }

    /// A page can lay a link under a button and move on at the same tap: its question must not stay
    /// up over the page that replaces it, nor arrive late on that page.
    func testAQuestionLeavesWithThePageItWasAskedOn() throws {
        var question: AppLinkRequest?
        let coordinator = makeCoordinator(onAppLinkTap: { question = $0 }) { _ in }
        func tap() { coordinator.handleLinkTap("mailto:help@example.org", onPageOf: "idp.example.org") }

        coordinator.handleNavigationStarted()
        coordinator.handlePageShown()
        // The page is shown but a slow image still loads: its links already work.
        tap()
        XCTAssertNotNil(question)
        coordinator.handleNavigationStarted()
        XCTAssertNil(question)
        tap()
        XCTAssertNil(question)

        // The next page never came: this one stays, and so do its links.
        coordinator.handleFailedNavigation(error: URLError(.cancelled), isStillLoading: true)
        tap()
        XCTAssertNil(question)
        coordinator.handleFailedNavigation(error: URLError(.timedOut), isStillLoading: false)
        tap()
        XCTAssertNotNil(question)
    }

    func testALostPageOffersTryAgainAndTakesItsQuestionAlong() {
        var question: AppLinkRequest?
        var progress: [WebLoginProgress] = []
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }, onAppLinkTap: { question = $0 }) { _ in }
        coordinator.handlePageShown()
        coordinator.handleLinkTap("mailto:help@example.org", onPageOf: "idp.example.org")
        coordinator.handlePageLost()
        XCTAssertNil(question)
        XCTAssertEqual(progress, [.failed])
    }

    /// The page's own scripts, against a live web view: a scripted click, a made-up click event and
    /// a scripted navigation are not a person's tap, and the message is out of their reach.
    func testAPageCannotOpenAnotherAppByItself() async throws {
        var asked: [AppLinkRequest?] = []
        var progress: [WebLoginProgress] = []
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }, onAppLinkTap: { asked.append($0) }) {
            _ in
        }
        let webView = makeLoginWebView()
        webView.navigationDelegate = coordinator
        coordinator.watchLinkTaps(in: webView)
        webView.loadHTMLString(
            "<a id=app href='mailto:help@example.org'>Mail</a>", baseURL: URL(string: "https://idp.example.org"))
        await waitUntil { progress.contains(.stopped) }

        // The listener is there and sees clicks: without this the assertions below prove nothing.
        let listens = try await webView.callAsyncJavaScript(
            "return !!window.webkit.messageHandlers.linkTap", contentWorld: WebLoginView.Coordinator.linkTapWorld)
        XCTAssertEqual(listens as? Bool, true)

        let reachable = try await webView.callAsyncJavaScript(
            """
            const link = document.getElementById('app');
            link.click();
            link.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true }));
            await new Promise(done => setTimeout(done, 100));
            location.href = 'otpauth://totp/Docs';
            const frame = document.createElement('iframe');
            frame.src = 'otpauth://totp/Docs';
            document.body.append(frame);
            await new Promise(done => setTimeout(done, 100));
            return !!(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.linkTap);
            """, contentWorld: .page)
        XCTAssertEqual(reachable as? Bool, false)
        XCTAssertEqual(asked.compactMap { $0 }, [])
        let stillThere = try await webView.evaluateJavaScript("!!document.getElementById('app')")
        XCTAssertEqual(stillThere as? Bool, true)
    }

    /// The signed-in SPA can go on to load other hosts' pages; that is not part of the login.
    func testNothingIsReportedAfterReachingTheServer() async {
        var progress: [WebLoginProgress] = []
        var completed = false
        let coordinator = makeCoordinator(onProgress: { progress.append($0) }) { _ in completed = true }
        coordinator.handleFinishedNavigation(to: URL(string: "https://docs.llun.dev/"))
        await waitUntil { completed }

        coordinator.handleNavigationStarted()
        coordinator.handleFinishedNavigation(to: URL(string: "https://idp.example.org/logout"))
        coordinator.handleFailedNavigation(error: URLError(.timedOut), isStillLoading: false)

        XCTAssertEqual(progress, [.reachedServer])
    }
}
