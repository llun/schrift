import XCTest

@testable import Schrift
@testable import SchriftCore

final class DocumentShareURLTests: XCTestCase {
    func testTheDocumentIDIsLowercasedAndTheURLEndsInASlash() {
        // Alphabetic hex: a dropped `.lowercased()` would change the output.
        let id = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEFFFF0000")!
        XCTAssertEqual(
            documentShareURL(serverOrigin: "https://docs.example.org", documentID: id)?.absoluteString,
            "https://docs.example.org/docs/aaaaaaaa-bbbb-4ccc-8ddd-eeeeffff0000/")
    }

    func testAnHTTPSOriginWithoutAPortIsCopiedAsIs() {
        let id = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let url = documentShareURL(serverOrigin: "https://docs.example.org", documentID: id)
        XCTAssertEqual(url?.absoluteString, "https://docs.example.org/docs/11111111-1111-4111-8111-111111111111/")
        XCTAssertEqual(url?.scheme, "https")
        XCTAssertNil(url?.port)
    }

    /// A self-hosted server on a non-default port is only reachable at that port: the server
    /// origin carries it, so the copied link must too (it used to be dropped).
    func testAnHTTPSOriginWithAPortKeepsThePort() {
        let id = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
        let url = documentShareURL(serverOrigin: "https://docs.example.org:8443", documentID: id)
        XCTAssertEqual(url?.absoluteString, "https://docs.example.org:8443/docs/11111111-1111-4111-8111-111111111111/")
        XCTAssertEqual(url?.port, 8443)
        XCTAssertEqual(url?.host, "docs.example.org")
    }

    /// A local development server is `http`: the copied link keeps the origin's own scheme
    /// instead of forcing `https`, which nothing serves.
    func testAnHTTPOriginKeepsItsSchemeAndPort() {
        let id = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
        let url = documentShareURL(serverOrigin: "http://localhost:8071", documentID: id)
        XCTAssertEqual(url?.absoluteString, "http://localhost:8071/docs/22222222-2222-4222-8222-222222222222/")
        XCTAssertEqual(url?.scheme, "http")
        XCTAssertEqual(url?.host, "localhost")
        XCTAssertEqual(url?.port, 8071)
    }

    /// The origin the app threads around is `siteOrigin`, which already lowercases the host
    /// and keeps an IPv6 literal's brackets — the link is that value plus the docs path.
    func testTheLinkIsTheSiteOriginPlusTheCanonicalDocsPath() throws {
        let id = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
        let origin = try XCTUnwrap(siteOrigin(for: URL(string: "http://[::1]:8071/api/v1.0/")!))
        XCTAssertEqual(
            documentShareURL(serverOrigin: origin, documentID: id)?.absoluteString,
            "http://[::1]:8071/docs/33333333-3333-4333-8333-333333333333/")
    }
}
