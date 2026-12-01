import Foundation

@testable import Schrift

/// Shared in-memory `CookieStoring` fake: `cookies(for:)` matches by domain
/// suffix the way `HTTPCookieStorage` does (exact host or leading-dot domain),
/// which is enough for the session-cookie persistence tests.
final class FakeCookieStorage: CookieStoring {
    private(set) var storedCookies: [HTTPCookie] = []

    func setCookie(_ cookie: HTTPCookie) {
        storedCookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
        storedCookies.append(cookie)
    }

    /// Like Foundation, drops every cookie whose domain does not domain-match the URL's host.
    func setCookies(_ cookies: [HTTPCookie], for URL: URL?, mainDocumentURL: URL?) {
        guard let host = URL?.host else { return }
        for cookie in cookies where Self.domain(of: cookie, matches: host) { setCookie(cookie) }
    }

    func cookies(for url: URL) -> [HTTPCookie]? {
        guard let host = url.host else { return nil }
        let matching = storedCookies.filter { Self.domain(of: $0, matches: host) }
        return matching.isEmpty ? nil : matching
    }

    private static func domain(of cookie: HTTPCookie, matches host: String) -> Bool {
        let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
        return host == domain || host.hasSuffix("." + domain)
    }

    func deleteCookie(_ cookie: HTTPCookie) {
        storedCookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
    }

    func removeCookies(since date: Date) {
        storedCookies.removeAll()
    }
}
