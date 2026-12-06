import XCTest

@testable import Schrift
@testable import SchriftCore

final class CSRFTests: XCTestCase {
    private func makeCookie(name: String, value: String, domain: String = "docs.example.org", path: String = "/")
        -> HTTPCookie
    {
        HTTPCookie(properties: [.domain: domain, .path: path, .name: name, .value: value])!
    }

    func testFindsCsrfTokenAmongMultipleCookies() {
        let cookies = [
            makeCookie(name: "docs_sessionid", value: "session-abc"), makeCookie(name: "csrftoken", value: "csrf-xyz"),
        ]
        XCTAssertEqual(csrfToken(from: cookies, host: "docs.example.org"), "csrf-xyz")
    }

    func testReturnsNilWhenNoCsrfCookiePresent() {
        XCTAssertNil(
            csrfToken(from: [makeCookie(name: "docs_sessionid", value: "session-abc")], host: "docs.example.org"))
    }

    /// A sibling app's parent-domain `csrftoken` never wins over the server's own, whatever the
    /// order: the exact host's beats `.host`'s, which beats a parent domain's.
    func testPrefersTheExactHostCookieOverDotHostOverAParentDomain() {
        let parent = makeCookie(name: "csrftoken", value: "parent", domain: ".example.org")
        let dotHost = makeCookie(name: "csrftoken", value: "dot-host", domain: ".docs.example.org")
        let host = makeCookie(name: "csrftoken", value: "host", domain: "docs.example.org")
        for cookies in [[parent, dotHost, host], [host, dotHost, parent]] {
            XCTAssertEqual(csrfToken(from: cookies, host: "docs.example.org"), "host")
        }
        for cookies in [[parent, dotHost], [dotHost, parent]] {
            XCTAssertEqual(csrfToken(from: cookies, host: "docs.example.org"), "dot-host")
        }
        // A lone parent-domain token is the server's (`CSRF_COOKIE_DOMAIN` on the parent domain).
        XCTAssertEqual(csrfToken(from: [parent], host: "docs.example.org"), "parent")
    }

    func testPrefersTheLongerPathWithinTheSameDomain() {
        let root = makeCookie(name: "csrftoken", value: "root")
        let api = makeCookie(name: "csrftoken", value: "api", path: "/api/")
        XCTAssertEqual(csrfToken(from: [root, api], host: "docs.example.org"), "api")
        XCTAssertEqual(csrfToken(from: [api, root], host: "docs.example.org"), "api")
    }

    func testIgnoresACsrfCookieForAnotherHost() {
        let other = makeCookie(name: "csrftoken", value: "other", domain: "sso.example.org")
        XCTAssertNil(csrfToken(from: [other], host: "docs.example.org"))
    }

    /// Two parent domains of the host on the same path: the closer one is the server's.
    func testPrefersTheCloserOfTwoParentDomains() {
        let far = makeCookie(name: "csrftoken", value: "far", domain: ".example.org")
        let near = makeCookie(name: "csrftoken", value: "near", domain: ".docs.example.org")
        for cookies in [[far, near], [near, far]] {
            XCTAssertEqual(csrfToken(from: cookies, host: "eu.docs.example.org"), "near")
        }
    }
}
