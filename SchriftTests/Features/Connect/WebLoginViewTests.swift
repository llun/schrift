import WebKit
import XCTest

@testable import Schrift
@testable import SchriftCore

@MainActor
final class WebLoginViewTests: XCTestCase {
    func testLoginWebViewIsInspectableInDebugBuilds() {
        // Tests only build in Debug (`@testable import` needs testability), so this pins the
        // Debug half. Release safety rests on the `#if DEBUG` in `makeLoginWebView()`.
        #if DEBUG
            XCTAssertTrue(makeLoginWebView().isInspectable)
        #endif
    }

    /// The Mac's Tab handler only works through this subclass.
    func testTheLoginWebViewIsTheOneWithTheTabHandler() {
        XCTAssertTrue(makeLoginWebView() is LoginWebView)
    }

    /// No white slab before the first page, and no see-through page after it.
    func testTheLoginWebViewIsSeeThroughOnlyUntilItsFirstPageCommits() {
        let webView = makeLoginWebView()
        XCTAssertFalse(webView.isOpaque)
        XCTAssertEqual(webView.backgroundColor, .clear)
        let clock = SignInGenerationClock()
        let coordinator = WebLoginView.Coordinator(
            serverURL: URL(string: "https://docs.example.org")!, onLoginComplete: { _, _ in },
            onCookiesWillChange: { clock.beginSwitch() }, onCookiesAbandoned: { clock.abandonSwitch($0) })

        coordinator.webView(webView, didCommit: nil)

        XCTAssertTrue(webView.isOpaque)
        XCTAssertEqual(webView.backgroundColor, .white)
    }

    /// Nobody can tap the hidden silent re-login, so it never opens another app.
    func testOnlyTheVisibleLoginsOpenAppLinks() throws {
        let serverURL = try XCTUnwrap(URL(string: "https://docs.example.org"))
        let sessionStore = SessionStore(
            userDefaults: InMemoryUserDefaults(), keychain: FakeKeychainStore(), cookieStorage: FakeCookieStorage())
        let silent = SilentReauthenticationView.makeWebLoginView(
            viewModel: ReauthenticationViewModel(serverURL: serverURL, sessionStore: sessionStore),
            attempt: SilentReauthenticationAttempt(escalate: {}), onAuthenticated: {})
        XCTAssertNil(silent.onAppLinkTap)
    }

    /// The Mac's Tab handler: skips hidden, disabled, inert and invisible fields, honours a
    /// positive `tabindex`, starts at the first field when nothing has focus, and wraps both ways.
    func testFocusStepScriptMovesThroughTheFormInTabOrder() async throws {
        let webView = WKWebView()
        let loaded = PageLoad()
        webView.navigationDelegate = loaded
        webView.loadHTMLString(
            """
            <a id=help href="#">Help</a><input id=email><input type=hidden id=h><input id=off disabled>
            <input id=gone style="display:none"><input id=ghost style="visibility:hidden">
            <fieldset disabled><input id=locked></fieldset><div inert><input id=behind></div>
            <input id=password><button id=go>Sign in</button>
            <input id=first tabindex=1>
            """, baseURL: nil)
        await waitUntil { loaded.finished }

        func step(_ forward: Bool) async throws -> String? {
            _ = try? await webView.evaluateJavaScript(LoginWebView.focusStepScript(forward: forward))
            return try await webView.evaluateJavaScript("document.activeElement.id") as? String
        }

        let forward = [
            try await step(true), try await step(true), try await step(true), try await step(true),
            try await step(true), try await step(true),
        ]
        XCTAssertEqual(forward, ["first", "help", "email", "password", "go", "first"])
        let backward = [try await step(false), try await step(false)]
        XCTAssertEqual(backward, ["go", "password"])
    }
}

@MainActor
private final class PageLoad: NSObject, WKNavigationDelegate {
    private(set) var finished = false

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
    }
}
