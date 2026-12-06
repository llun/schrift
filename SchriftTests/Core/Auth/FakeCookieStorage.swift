import Foundation

@testable import Schrift
@testable import SchriftCore

/// Shared in-memory `CookieStoring` fake: `cookies(for:)` matches by domain
/// suffix the way `HTTPCookieStorage` does (exact host or leading-dot domain, case-insensitively)
/// and by RFC 6265 path match, so a cookie scoped to `/api/` is not one of the
/// server root's. Expiry is not modelled.
final class FakeCookieStorage: CookieStoring {
    private(set) var storedCookies: [HTTPCookie] = []

    var cookies: [HTTPCookie]? { storedCookies }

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
        let path = url.path().isEmpty ? "/" : url.path()
        let matching = storedCookies.filter { Self.domain(of: $0, matches: host) && Self.path(of: $0, matches: path) }
        return matching.isEmpty ? nil : matching
    }

    private static func domain(of cookie: HTTPCookie, matches host: String) -> Bool {
        let domain = (cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain).lowercased()
        let host = host.lowercased()
        return host == domain || host.hasSuffix("." + domain)
    }

    private static func path(of cookie: HTTPCookie, matches path: String) -> Bool {
        path == cookie.path
            || path.hasPrefix(cookie.path)
                && (cookie.path.hasSuffix("/") || path.dropFirst(cookie.path.count).hasPrefix("/"))
    }

    func deleteCookie(_ cookie: HTTPCookie) {
        storedCookies.removeAll { $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path }
    }

    func removeCookies(since date: Date) {
        storedCookies.removeAll()
    }
}
