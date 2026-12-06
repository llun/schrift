import Foundation

#if canImport(WebKit)
    import WebKit
#endif

public func authenticationURL(server: URL) -> URL {
    server.appendingPathComponent("api/v1.0/authenticate/")
}

/// Hostnames are case-insensitive, and WebKit always reports `url.host` lowercased. An
/// exact `==` against a `serverHost` carrying the capital iOS autocapitalization put there
/// (`Notes.liiib.re`) never matched, so login never completed and the sheet stayed open on
/// the already-signed-in web app. `normalizedServerURL` lowercases the host now; comparing
/// case-insensitively here keeps a `serverHost` from any other source correct too. This
/// remains an **exact** host match — never a suffix or substring one.
public func isLoginNavigationComplete(url: URL, serverHost: String, apiPathPrefix: String = "/api/v1.0/") -> Bool {
    guard let host = url.host, host.caseInsensitiveCompare(serverHost) == .orderedSame else { return false }
    return !url.path.hasPrefix(apiPathPrefix)
}

public protocol CookieStoring {
    func setCookie(_ cookie: HTTPCookie)
    /// Drops any cookie whose domain does not domain-match `URL`'s host, unlike `setCookie(_:)`.
    func setCookies(_ cookies: [HTTPCookie], for URL: URL?, mainDocumentURL: URL?)
    func cookies(for url: URL) -> [HTTPCookie]?
    /// Every cookie in the storage, whatever its domain or path.
    var cookies: [HTTPCookie]? { get }
    func deleteCookie(_ cookie: HTTPCookie)
    func removeCookies(since date: Date)
}

extension HTTPCookieStorage: CookieStoring {}

/// Writes only `serverCookies(_:host:)` of `cookies` (the login web view's store also holds the
/// IdP's, sibling sites' and earlier servers' cookies), through `setCookies(_:for:)` so CFNetwork's
/// own domain and public-suffix checks apply too, then prunes the jar to the server's cookies.
func syncCookies(_ cookies: [HTTPCookie], for serverURL: URL, into storage: CookieStoring) {
    storage.setCookies(serverCookies(cookies, host: serverURL.host ?? ""), for: serverURL, mainDocumentURL: nil)
    pruneCookies(in: storage, keepingFor: serverURL)
}

/// Deletes every cookie in `storage` that `serverCookies(_:host:)` does not keep for `serverURL`.
/// Filtering what goes in is not enough: older builds copied every WebKit cookie here, persistent
/// ones survive upgrades, and a shadowing parent-domain `csrftoken`/`sessionid` left in the jar is
/// still sent, where Django reads the last duplicate.
func pruneCookies(in storage: CookieStoring, keepingFor serverURL: URL) {
    let all = storage.cookies ?? []
    let kept = serverCookies(all, host: serverURL.host ?? "")
    for cookie in all where !kept.contains(where: { $0 === cookie }) {
        storage.deleteCookie(cookie)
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
    let domain = canonicalCookieHost(cookie.domain)
    let host = canonicalCookieHost(host)
    return !host.isEmpty && (domain == host || domain == "." + host)
}

/// Lowercased, without the trailing dot of a fully qualified name (`docs.llun.dev.`).
func canonicalCookieHost(_ name: String) -> String {
    let name = name.lowercased()
    return name.hasSuffix(".") ? String(name.dropLast()) : name
}

/// RFC 6265 domain match, case-insensitive and ignoring a trailing dot: `.example.org` matches that
/// host and its subdomains, a domain without the leading dot (host-only) matches only that exact
/// host. An empty host or domain (`""`, `"."`) matches nothing, and an IP address only exactly.
func cookieDomain(_ domain: String, matches host: String) -> Bool {
    let domain = canonicalCookieHost(domain)
    let host = canonicalCookieHost(host)
    let bare = domain.hasPrefix(".") ? String(domain.dropFirst()) : domain
    guard !host.isEmpty, !bare.isEmpty else { return false }
    return host == bare || (domain.hasPrefix(".") && !isIPAddressHost(host) && host.hasSuffix(domain))
}

/// An IPv6 literal (has a colon) or IPv4 (numeric last label, as WHATWG URL parsing treats it).
/// shortcut: hex last labels (`0x7f`) are not recognised; no real cookie domain targets one.
func isIPAddressHost(_ host: String) -> Bool {
    let last = host.split(separator: ".").last ?? ""
    return host.contains(":") || (!last.isEmpty && last.allSatisfy { $0.isASCII && $0.isNumber })
}

/// RFC 6265 path match of a request path against a cookie's path (an empty path counts as "/").
func cookiePath(_ path: String, matches cookiePath: String) -> Bool {
    let path = path.isEmpty ? "/" : path
    let cookiePath = cookiePath.isEmpty ? "/" : cookiePath
    return path == cookiePath
        || (path.hasPrefix(cookiePath)
            && (cookiePath.hasSuffix("/") || path.dropFirst(cookiePath.count).hasPrefix("/")))
}

#if canImport(WebKit)

    /// What `clearWebLoginCache` removes. Never cookies: the IdP's single sign-on lives there.
    let webLoginCacheDataTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache]

    /// The login web view's own HTTP cache (`WKWebsiteDataStore.default()`) holds pages it loaded
    /// for whichever account signed in last.
    @MainActor
    public func clearWebLoginCache() {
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
    @MainActor public private(set) var pendingWebLoginDataClear: Task<Void, Never>?

    @MainActor
    public func clearWebLoginSiteData(includingCookies: Bool) {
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

#endif
