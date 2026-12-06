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

    /// The Mac's Tab handler: skips hidden, disabled and invisible fields, honours a positive
    /// `tabindex`, and wraps both ways.
    func testFocusStepScriptMovesThroughTheFormInTabOrder() async throws {
        let webView = WKWebView()
        let loaded = PageLoad()
        webView.navigationDelegate = loaded
        webView.loadHTMLString(
            """
            <input id=email><input type=hidden id=h><input id=off disabled>
            <input id=gone style="display:none"><input id=password><button id=go>Sign in</button>
            <a id=first href="#" tabindex=1>Help</a>
            """, baseURL: nil)
        await loaded.wait()

        func step(_ forward: Bool) async throws -> String? {
            _ = try? await webView.evaluateJavaScript(LoginWebView.focusStepScript(forward: forward))
            return try await webView.evaluateJavaScript("document.activeElement.id") as? String
        }
        _ = try await webView.evaluateJavaScript("document.getElementById('email').focus()")

        let forward = [try await step(true), try await step(true), try await step(true), try await step(true)]
        XCTAssertEqual(forward, ["password", "go", "first", "email"])
        let backward = [try await step(false), try await step(false)]
        XCTAssertEqual(backward, ["first", "go"])
    }
}

@MainActor
private final class PageLoad: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var finished = false

    func wait() async {
        if finished { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finished = true
        continuation?.resume()
        continuation = nil
    }
}
