import Foundation

/// The server's own `csrftoken` wins: the exact host's, then `.host`'s, then a parent domain's,
/// the longest path breaking a tie, then the closest (longest) domain. Cookie order is no guide,
/// so a sibling app's parent-domain `csrftoken` that reached the jar can never be the one sent.
func csrfToken(from cookies: [HTTPCookie], host: String) -> String? {
    let host = canonicalCookieHost(host)
    func rank(_ cookie: HTTPCookie) -> (Int, Int, Int) {
        let domain = canonicalCookieHost(cookie.domain)
        return (domain == host ? 0 : domain == "." + host ? 1 : 2, -cookie.path.count, -domain.count)
    }
    return cookies.filter { $0.name == "csrftoken" && cookieDomain($0.domain, matches: host) }
        .min { rank($0) < rank($1) }?.value
}
