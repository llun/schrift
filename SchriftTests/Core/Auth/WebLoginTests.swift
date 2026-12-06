import XCTest

@testable import Schrift
@testable import SchriftCore

final class WebLoginTests: XCTestCase {
    func testAuthenticationURLAppendsAuthenticatePath() {
        let server = URL(string: "https://docs.llun.dev")!
        XCTAssertEqual(authenticationURL(server: server).absoluteString, "https://docs.llun.dev/api/v1.0/authenticate/")
    }

    func testAuthenticationURLHandlesTrailingSlashOnServer() {
        let server = URL(string: "https://docs.llun.dev/")!
        XCTAssertEqual(authenticationURL(server: server).absoluteString, "https://docs.llun.dev/api/v1.0/authenticate/")
    }

    /// The authenticate hop, the IdP, and the API callback are all mid-flow, as is a different host or a
    /// look-alike suffix (case-insensitivity must not become substring- or suffix-matching).
    func testNavigationBeforeTheLoginLandsIsNotComplete() {
        let cases: [(url: String, serverHost: String)] = [
            ("https://docs.llun.dev/api/v1.0/authenticate/", "docs.llun.dev"),
            ("https://idp.example.com/login?client_id=docs", "docs.llun.dev"),
            ("https://docs.llun.dev/api/v1.0/callback/?code=abc&state=xyz", "docs.llun.dev"),
            // The API-path exclusion must survive a case difference in the host.
            ("https://notes.liiib.re/api/v1.0/callback/?code=abc", "Notes.liiib.re"),
            ("https://evil.example.org/", "notes.liiib.re"),
            ("https://notes.liiib.re.evil.org/", "notes.liiib.re"),
        ]
        for testCase in cases {
            XCTAssertFalse(
                isLoginNavigationComplete(url: URL(string: testCase.url)!, serverHost: testCase.serverHost),
                testCase.url)
        }
    }

    /// Landing anywhere non-API on the server host completes the login, including the bare host with no
    /// trailing slash (the docs backend's default `LOGIN_REDIRECT_URL`, whose `path` is ""). WebKit reports
    /// `url.host` lowercased, so a `serverHost` carrying the capital iOS autocapitalization put there
    /// (`Notes.liiib.re`) must still match — it once left the login sheet open on the signed-in web app.
    func testLandingOnTheServerHostCompletesTheLoginRegardlessOfCase() {
        let cases: [(url: String, serverHost: String)] = [
            ("https://docs.llun.dev/", "docs.llun.dev"),
            ("https://docs.llun.dev/some/spa/route", "docs.llun.dev"),
            ("https://docs.llun.dev", "docs.llun.dev"),
            ("https://notes.liiib.re/", "Notes.liiib.re"),
            ("https://notes.liiib.re/", "NOTES.LIIIB.RE"),
        ]
        for testCase in cases {
            XCTAssertTrue(
                isLoginNavigationComplete(url: URL(string: testCase.url)!, serverHost: testCase.serverHost),
                testCase.url)
        }
    }

    private let server = URL(string: "https://docs.llun.dev")!

    private func cookie(_ name: String, _ value: String, domain: String, path: String = "/") -> HTTPCookie {
        HTTPCookie(properties: [.domain: domain, .path: path, .name: name, .value: value])!
    }

    func testSyncCookiesForwardsEachServerCookieToStorage() {
        let fake = FakeCookieStorage()

        syncCookies(
            [
                cookie("docs_sessionid", "abc", domain: "docs.llun.dev"),
                cookie("csrftoken", "xyz", domain: "docs.llun.dev"),
            ],
            for: server, into: fake)

        XCTAssertEqual(fake.storedCookies.count, 2)
        XCTAssertEqual(Set(fake.storedCookies.map(\.name)), Set(["docs_sessionid", "csrftoken"]))
    }

    func testSyncCookiesWithEmptyArrayDoesNothing() {
        let fake = FakeCookieStorage()
        syncCookies([], for: server, into: fake)
        XCTAssertTrue(fake.storedCookies.isEmpty)
    }

    /// The login web view's store holds the IdP's and sibling sites' cookies too; only the
    /// server's reach the API jar. A lone parent-domain session cookie is the server's
    /// (`SESSION_COOKIE_DOMAIN` set to the parent domain) and is kept; the host is matched
    /// case-insensitively.
    func testSyncCookiesKeepsOnlyCookiesThatApplyToTheServer() {
        let fake = FakeCookieStorage()

        syncCookies(
            [
                cookie("KEYCLOAK_SESSION", "idp", domain: "idp.example.org"),
                cookie("sso_session", "sibling", domain: "sso.llun.dev"),
                cookie("other", "elsewhere", domain: ".example.org"),
                cookie("sessionid", "parent-session", domain: ".llun.dev"),
                cookie("csrftoken", "host-csrf", domain: "docs.llun.dev"),
                cookie("lang", "en", domain: ".docs.llun.dev"),
            ],
            for: URL(string: "https://Docs.llun.dev")!, into: fake)

        XCTAssertEqual(
            Set(fake.storedCookies.map { "\($0.name)@\($0.domain)" }),
            ["sessionid@.llun.dev", "csrftoken@docs.llun.dev", "lang@.docs.llun.dev"])
    }

    /// A sibling app's parent-domain `csrftoken`/`sessionid` must not shadow the server's own:
    /// on a name clash with an overlapping path only the server's host cookie survives, in either
    /// order; a parent-domain cookie whose name the server does not use is kept.
    func testSyncCookiesDropsAParentDomainCookieTheServersOwnCookieShadows() {
        let parentFirst = [
            cookie("csrftoken", "sibling-csrf", domain: ".llun.dev"),
            cookie("sessionid", "sibling-session", domain: ".llun.dev", path: "/api/"),
            cookie("theme", "dark", domain: ".llun.dev"),
            cookie("csrftoken", "host-csrf", domain: "docs.llun.dev"),
            cookie("sessionid", "host-session", domain: ".docs.llun.dev"),
        ]
        for cookies in [parentFirst, parentFirst.reversed()] {
            let fake = FakeCookieStorage()

            syncCookies(cookies, for: server, into: fake)

            XCTAssertEqual(
                Set(fake.storedCookies.map { "\($0.name)=\($0.value)" }),
                ["csrftoken=host-csrf", "sessionid=host-session", "theme=dark"])
        }
    }

    /// Domain matching is RFC 6265's: a leading dot covers subdomains, a host-only domain only
    /// itself, and a look-alike suffix never matches. A trailing dot on either side is the same
    /// name; an empty host or domain matches nothing; an IP address is never suffix-matched.
    func testCookieDomainMatching() {
        XCTAssertTrue(cookieDomain(".llun.dev", matches: "docs.llun.dev"))
        XCTAssertTrue(cookieDomain(".llun.dev", matches: "llun.dev"))
        XCTAssertTrue(cookieDomain("DOCS.llun.dev", matches: "docs.LLUN.dev"))
        XCTAssertFalse(cookieDomain("llun.dev", matches: "docs.llun.dev"))
        XCTAssertFalse(cookieDomain(".un.dev", matches: "docs.llun.dev"))
        XCTAssertFalse(cookieDomain(".docs.llun.dev", matches: "llun.dev"))
        XCTAssertFalse(cookieDomain("sso.llun.dev", matches: "docs.llun.dev"))

        XCTAssertTrue(cookieDomain(".llun.dev.", matches: "docs.llun.dev"))
        XCTAssertTrue(cookieDomain(".llun.dev", matches: "docs.llun.dev."))
        XCTAssertTrue(cookieDomain("docs.llun.dev", matches: "docs.llun.dev."))

        for domain in ["", ".", ".."] {
            XCTAssertFalse(cookieDomain(domain, matches: "docs.llun.dev"), "domain \(domain)")
        }
        XCTAssertFalse(cookieDomain(".llun.dev", matches: ""))
        XCTAssertFalse(cookieDomain("", matches: ""))
        XCTAssertFalse(cookieDomain(".", matches: "."))

        XCTAssertTrue(cookieDomain("192.168.1.10", matches: "192.168.1.10"))
        XCTAssertFalse(cookieDomain(".1.10", matches: "192.168.1.10"))
        XCTAssertFalse(cookieDomain(".168.1.10", matches: "192.168.1.10"))
        XCTAssertTrue(cookieDomain("::1", matches: "::1"))
        XCTAssertFalse(cookieDomain(".1", matches: "fe80::1"))
    }

    /// Filtering what goes in is not enough: older builds copied every WebKit cookie into the jar
    /// and persistent ones survive upgrades. The handover prunes every cookie the server would not
    /// keep (the IdP's, a sibling host's, a parent-domain `csrftoken` the server's own shadows),
    /// while a lone parent-domain `sessionid` (the server's `SESSION_COOKIE_DOMAIN`) stays.
    func testSyncCookiesPrunesTheJarToTheServersCookies() {
        let fake = FakeCookieStorage()
        fake.setCookie(cookie("KEYCLOAK_SESSION", "idp", domain: "idp.example.org"))
        fake.setCookie(cookie("sso_session", "sibling", domain: "sso.llun.dev"))
        fake.setCookie(cookie("csrftoken", "sibling-csrf", domain: ".llun.dev"))
        fake.setCookie(cookie("sessionid", "parent-session", domain: ".llun.dev"))

        syncCookies([cookie("csrftoken", "host-csrf", domain: "docs.llun.dev")], for: server, into: fake)

        XCTAssertEqual(
            Set(fake.storedCookies.map { "\($0.name)=\($0.value)" }),
            ["csrftoken=host-csrf", "sessionid=parent-session"])
    }

    /// The handover writes through `setCookies(_:for:)` on a real store, so CFNetwork's own rules
    /// apply on top of `serverCookies`: a cookie scoped to a public suffix never gets in.
    func testSyncCookiesLeavesCFNetworkToRefuseAPublicSuffixCookie() throws {
        let storage = try XCTUnwrap(URLSessionConfiguration.ephemeral.httpCookieStorage)

        syncCookies(
            [cookie("tracker", "suffix", domain: ".dev"), cookie("csrftoken", "host-csrf", domain: "docs.llun.dev")],
            for: server, into: storage)

        XCTAssertEqual((storage.cookies ?? []).map(\.value), ["host-csrf"])
    }
}
