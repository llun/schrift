import XCTest

@testable import SchriftCore

final class ServerConfigClientTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> DocsAPIClient {
        DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
    }

    func testFetchesConfigVersion() async throws {
        let responseBody = #"{"RELEASE_VERSION":"5.4.1"}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertTrue(request.url!.absoluteString.hasSuffix("/api/v1.0/config/"))
            return .init(statusCode: 200, headers: [:], body: responseBody, error: nil)
        }
        let client = makeClient()

        let config = try await client.serverConfig()

        XCTAssertEqual(config.version, "5.4.1")
    }

    func testMissingVersionTolerated() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }
        let client = makeClient()

        let config = try await client.serverConfig()

        XCTAssertNil(config.version)
    }

    func testDecodesCollaborationWsUrl() async throws {
        let body = #"{"RELEASE_VERSION":"5.4.1","COLLABORATION_WS_URL":"wss://docs.example.org/collaboration/ws/"}"#
            .data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let config = try await makeClient().serverConfig()

        XCTAssertEqual(config.collaborationWsUrl, "wss://docs.example.org/collaboration/ws/")
    }

    func testAbsentCollaborationWsUrlDecodesToNil() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }

        let config = try await makeClient().serverConfig()

        XCTAssertNil(config.collaborationWsUrl)
    }

    /// The deployment's upload cap, which the native upload path refuses past before queueing.
    func testDecodesDocumentImageMaxSize() async throws {
        let body = #"{"RELEASE_VERSION":"5.4.1","DOCUMENT_IMAGE_MAX_SIZE":10485760}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let config = try await makeClient().serverConfig()

        XCTAssertEqual(config.documentImageMaxSize, 10_485_760)
    }

    func testAbsentDocumentImageMaxSizeDecodesToNil() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }

        let config = try await makeClient().serverConfig()

        XCTAssertNil(config.documentImageMaxSize)
    }

    /// How long a deleted page stays restorable: the Recently deleted rows count down from it.
    func testDecodesTrashbinCutoffDays() async throws {
        let body = #"{"RELEASE_VERSION":"6.1.1","TRASHBIN_CUTOFF_DAYS":7}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let config = try await makeClient().serverConfig()

        XCTAssertEqual(config.trashbinCutoffDays, 7)
        XCTAssertEqual(config.trashbinCutoff, 7)
    }

    /// A deployment that leaves the key out keeps pages for the Docs default, not for nothing.
    func testAbsentTrashbinCutoffFallsBackToThirtyDays() async throws {
        MockURLProtocol.stubHandler = { _ in
            .init(statusCode: 200, headers: [:], body: "{}".data(using: .utf8)!, error: nil)
        }

        let config = try await makeClient().serverConfig()

        XCTAssertNil(config.trashbinCutoffDays)
        XCTAssertEqual(config.trashbinCutoff, 30)
    }

    // MARK: - Docs 6 (yhub)

    /// A Docs 6 release uses yhub even when its advertised URL has the legacy shape;
    /// the release major and URL shape each identify yhub when available.
    func testDocs6ReleaseOrYHubURLShapeUsesTheCollaborationServer() {
        let byVersionWithLegacyURL = ServerConfig(
            releaseVersion: "6.0.0", collaborationWsUrl: "wss://docs.example.org/collaboration/ws/")
        let byShape = ServerConfig(collaborationWsUrl: "wss://docs.example.org/collaboration/ws/v1/docs")
        let hocuspocus = ServerConfig(
            releaseVersion: "5.7.0", collaborationWsUrl: "wss://docs.example.org/collaboration/ws/")

        XCTAssertTrue(byVersionWithLegacyURL.usesCollaborationYDocServer)
        XCTAssertTrue(byShape.usesCollaborationYDocServer)
        XCTAssertFalse(hocuspocus.usesCollaborationYDocServer)
    }

    /// The org is interpolated into a request path, so only plain URL-safe text is taken from
    /// config; anything else — including a dot segment that would resolve out of the route —
    /// falls back to yhub's default.
    func testTheCollaborationOrgIsTakenOnlyWhenItIsPlainPathText() {
        let cases: [(url: String?, org: String)] = [
            ("wss://docs.example.org/collaboration/ws/v1/acme-team", "acme-team"),
            ("wss://docs.example.org/collaboration/ws/v1/acme/", "acme"),
            ("wss://docs.example.org/collaboration/ws/v1/a%2Fb", "docs"),
            ("wss://docs.example.org/collaboration/ws/v1/..", "docs"),
            ("wss://docs.example.org/collaboration/ws/", "docs"),
            (nil, "docs"),
        ]
        for (url, org) in cases {
            XCTAssertEqual(
                ServerConfig(releaseVersion: "6.0.0", collaborationWsUrl: url).collaborationOrg, org, "\(url ?? "nil")")
        }
    }

    /// The content-save route is decided only by a definitive config; an unversioned,
    /// non-yhub config proves nothing and leaves the save to discover it.
    func testContentSaveRouteFollowsTheConfig() {
        XCTAssertEqual(ContentSaveRoute(config: ServerConfig(releaseVersion: "6.1.2")), .collaborationYDoc(org: "docs"))
        XCTAssertEqual(
            ContentSaveRoute(config: ServerConfig(collaborationWsUrl: "wss://docs.example.org/collaboration/ws/v1/x")),
            .collaborationYDoc(org: "x"))
        XCTAssertEqual(ContentSaveRoute(config: ServerConfig(releaseVersion: "5.10.0")), .legacyContent)
        XCTAssertNil(ContentSaveRoute(config: ServerConfig()))
        XCTAssertNil(
            ContentSaveRoute(config: ServerConfig(collaborationWsUrl: "wss://docs.example.org/collaboration/ws/")))
    }

    func testFetchingADocs6ConfigRecordsTheCollaborationSaveRoute() async throws {
        let body = #"{"RELEASE_VERSION":"6.0.0"}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }
        let client = makeClient()

        _ = try await client.serverConfig()

        let route = await client.contentSaveRoute
        XCTAssertEqual(route, .collaborationYDoc(org: "docs"))
    }
}
