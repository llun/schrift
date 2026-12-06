import XCTest

@testable import Schrift
@testable import SchriftCore

final class DocsAPIErrorTests: XCTestCase {
    /// The 401 → `sessionExpired` mapping is exercised end to end by `DocsAPIClientTests`.
    func testMapsPlainStatusCodesToTheirErrors() {
        let cases: [(Int, DocsAPIError)] = [
            (403, .forbidden),
            (404, .notFound),
            (500, .server(statusCode: 500)),
            (429, .rateLimited(retryAfter: nil)),
        ]
        for (status, expected) in cases {
            XCTAssertEqual(DocsAPIErrorMapper.map(statusCode: status, headers: [:]), expected, "\(status)")
        }
    }

    /// Django serves a plain HTML page when the *route* is absent; DRF answers a missing
    /// *object* with JSON. Conflating them made a backend without `formatted-content/`
    /// report every one of its documents as deleted.
    func testHTML404MapsToRouteNotFound() {
        XCTAssertEqual(
            DocsAPIErrorMapper.map(statusCode: 404, headers: ["Content-Type": "text/html; charset=utf-8"]),
            .routeNotFound)
        // Header names are case-insensitive and HTTPURLResponse does not normalize them.
        XCTAssertEqual(
            DocsAPIErrorMapper.map(statusCode: 404, headers: ["content-type": "TEXT/HTML"]), .routeNotFound)
    }

    /// Only positive evidence of HTML downgrades a 404. An unlabelled or JSON 404 stays
    /// `.notFound`, because the delete and cache-purge paths key off it.
    func testJSONOrUnlabelled404StaysNotFound() {
        XCTAssertEqual(
            DocsAPIErrorMapper.map(statusCode: 404, headers: ["Content-Type": "application/json"]), .notFound)
        XCTAssertEqual(DocsAPIErrorMapper.map(statusCode: 404, headers: [:]), .notFound)
    }

    /// On a refusal read only an `application/json` 403/404 is a refusal: a proxy's HTML 403, a
    /// router's plain-text 404 or an empty answer is no answer (an HTML 404 stays a missing route).
    /// Everywhere else (a CSRF failure page on a mutating route) the mapping is unchanged.
    func testOnlyAJSONRefusalCountsOnARefusalRead() {
        let html = ["Content-Type": "text/html; charset=utf-8"]
        let text = ["Content-Type": "text/plain"]
        let json = ["content-type": "Application/JSON; charset=utf-8"]
        for (headers, forbidden, notFound): ([String: String], DocsAPIError, DocsAPIError) in [
            (html, .server(statusCode: 403), .routeNotFound),
            (text, .server(statusCode: 403), .server(statusCode: 404)),
            ([:], .server(statusCode: 403), .server(statusCode: 404)),
            (json, .forbidden, .notFound),
        ] {
            XCTAssertEqual(
                DocsAPIErrorMapper.map(statusCode: 403, headers: headers, requiresJSONRefusal: true), forbidden,
                "\(headers)")
            XCTAssertEqual(
                DocsAPIErrorMapper.map(statusCode: 404, headers: headers, requiresJSONRefusal: true), notFound,
                "\(headers)")
        }
        XCTAssertEqual(DocsAPIErrorMapper.map(statusCode: 403, headers: html), .forbidden)
        XCTAssertEqual(DocsAPIErrorMapper.map(statusCode: 403, headers: text), .forbidden)
        XCTAssertEqual(DocsAPIErrorMapper.map(statusCode: 404, headers: text), .notFound)
    }

    func testMapsTooManyRequestsWithRetryAfter() {
        XCTAssertEqual(
            DocsAPIErrorMapper.map(statusCode: 429, headers: ["Retry-After": "30"]),
            .rateLimited(retryAfter: 30)
        )
    }
}
