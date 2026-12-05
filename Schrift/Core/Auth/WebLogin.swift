import Foundation
import WebKit

func authenticationURL(server: URL) -> URL {
    server.appendingPathComponent("api/v1.0/authenticate/")
}

/// Hostnames are case-insensitive, and WebKit always reports `url.host` lowercased. An
/// exact `==` against a `serverHost` carrying the capital iOS autocapitalization put there
/// (`Notes.liiib.re`) never matched, so login never completed and the sheet stayed open on
/// the already-signed-in web app. `normalizedServerURL` lowercases the host now; comparing
/// case-insensitively here keeps a `serverHost` from any other source correct too. This
/// remains an **exact** host match — never a suffix or substring one.
func isLoginNavigationComplete(url: URL, serverHost: String, apiPathPrefix: String = "/api/v1.0/") -> Bool {
    guard let host = url.host, host.caseInsensitiveCompare(serverHost) == .orderedSame else { return false }
    return !url.path.hasPrefix(apiPathPrefix)
}

protocol CookieStoring {
    func setCookie(_ cookie: HTTPCookie)
    /// Drops any cookie whose domain does not domain-match `URL`'s host, unlike `setCookie(_:)`.
    func setCookies(_ cookies: [HTTPCookie], for URL: URL?, mainDocumentURL: URL?)
    func cookies(for url: URL) -> [HTTPCookie]?
    func deleteCookie(_ cookie: HTTPCookie)
    func removeCookies(since date: Date)
}

extension HTTPCookieStorage: CookieStoring {}

/// Writes only `serverCookies(_:host:)` of `cookies`: the login web view's store also holds the
/// IdP's, sibling sites' and earlier servers' cookies, and none of those belong in the API's jar.
func syncCookies(_ cookies: [HTTPCookie], serverHost: String, into storage: CookieStoring) {
    for cookie in serverCookies(cookies, host: serverHost) {
        storage.setCookie(cookie)
    }
}

/// The cookies that apply to `host` (RFC 6265 domain match), including a parent-domain one: some
/// Docs deployments set `SESSION_COOKIE_DOMAIN` to a parent domain on purpose. On a name clash with
/// the server's own cookie (`host` or `.host`) on an overlapping path, a parent-domain cookie (a
/// sibling app's `csrftoken` for `.llun.dev`, say) is dropped, so it can never shadow the server's.
func serverCookies(_ cookies: [HTTPCookie], host: String) -> [HTTPCookie] {
    let applicable = cookies.filter { cookieDomain($0.domain, matches: host) }
    let own = applicable.filter { isServerHostCookie($0, host: host) }
    return applicable.filter { cookie in
        isServerHostCookie(cookie, host: host)
            || !own.contains {
                $0.name == cookie.name
                    && (cookiePath($0.path, matches: cookie.path) || cookiePath(cookie.path, matches: $0.path))
            }
    }
}

/// Set by the server for its own host: host-only (`host`) or `Domain=host` (`.host`).
func isServerHostCookie(_ cookie: HTTPCookie, host: String) -> Bool {
    let domain = cookie.domain.lowercased()
    let host = host.lowercased()
    return domain == host || domain == "." + host
}

/// RFC 6265 domain match, case-insensitive: `.example.org` matches that host and its subdomains,
/// a domain without the leading dot (host-only) matches only that exact host.
func cookieDomain(_ domain: String, matches host: String) -> Bool {
    let domain = domain.lowercased()
    let host = host.lowercased()
    return domain.hasPrefix(".") ? host == domain.dropFirst() || host.hasSuffix(domain) : host == domain
}

/// RFC 6265 path match of a request path against a cookie's path (an empty path counts as "/").
func cookiePath(_ path: String, matches cookiePath: String) -> Bool {
    let path = path.isEmpty ? "/" : path
    let cookiePath = cookiePath.isEmpty ? "/" : cookiePath
    return path == cookiePath
        || (path.hasPrefix(cookiePath)
            && (cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).hasPrefix("/")))
}

/// What `clearWebLoginCache` removes. Never cookies: the IdP's single sign-on lives there.
let webLoginCacheDataTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]

/// The login web view's own HTTP cache (`WKWebsiteDataStore.default()`) holds pages it loaded
/// for whichever account signed in last.
@MainActor
func clearWebLoginCache() {
    WKWebsiteDataStore.default().removeData(ofTypes: webLoginCacheDataTypes, modifiedSince: .distantPast) {}
}

/// Everything the login web view stores: on a sign-out, cookies too (the IdP's single sign-on
/// with them, so the next sign-in asks for a password); on an account change, all but cookies.
@MainActor
func webLoginSiteDataTypes(includingCookies: Bool) -> Set<String> {
    var types = WKWebsiteDataStore.allWebsiteDataTypes()
    if !includingCookies { types.remove(WKWebsiteDataTypeCookies) }
    return types
}

/// The latest wipe of the login web view's store, until it finishes: a sign-in started right
/// after a sign-out waits for it, so the old IdP session cannot answer that login.
@MainActor private(set) var pendingWebLoginDataClear: Task<Void, Never>?

@MainActor
func clearWebLoginSiteData(includingCookies: Bool) {
    let types = webLoginSiteDataTypes(includingCookies: includingCookies)
    let previous = pendingWebLoginDataClear
    let clear = Task { @MainActor in
        await previous?.value
        await WKWebsiteDataStore.default().removeData(ofTypes: types, modifiedSince: .distantPast)
    }
    pendingWebLoginDataClear = clear
    Task { @MainActor in
        await clear.value
        if pendingWebLoginDataClear == clear { pendingWebLoginDataClear = nil }
    }
}
