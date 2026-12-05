import Foundation

/// The server's own `csrftoken` wins: the exact host's, then `.host`'s, then a parent domain's,
/// the longest path breaking a tie. Cookie order is no guide, so a sibling app's parent-domain
/// `csrftoken` that reached the jar can never be the one sent.
func csrfToken(from cookies: [HTTPCookie], host: String) -> String? {
    let host = host.lowercased()
    func rank(_ cookie: HTTPCookie) -> (Int, Int) {
        let domain = cookie.domain.lowercased()
        return (domain == host ? 0 : domain == "." + host ? 1 : 2, -cookie.path.count)
    }
    return cookies.filter { $0.name == "csrftoken" && cookieDomain($0.domain, matches: host) }
        .min { rank($0) < rank($1) }?.value
}
