import XCTest

@testable import SchriftCore

final class PageHistoryEndpointsClientTests: XCTestCase {
    // Letters, so a dropped `.lowercased()` fails the path assertions.
    private let documentID = UUID(uuidString: "AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE")!
    private let config = #"""
        {"RELEASE_VERSION":"6.2.0","COLLABORATION_WS_URL":"wss://docs.example.org/collaboration/ws/v1/team",
        "COLLABORATION_VERSION_GRANULARITY_MS":1000}
        """#

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    /// Answers `body` and hands every request but the config's to `check`.
    private func makeClient(
        _ body: String, check: @escaping @Sendable (URLRequest) -> Void = { _ in }
    ) -> DocsAPIClient {
        let config = config
        MockURLProtocol.stubHandler = { request in
            let isConfig = request.url!.path.hasSuffix("/config")
            if !isConfig { check(request) }
            return .init(statusCode: 200, headers: [:], body: Data((isConfig ? config : body).utf8), error: nil)
        }
        return DocsAPIClient(
            baseURL: URL(string: "https://docs.example.org/api/v1.0/")!, session: MockURLProtocol.makeSession(),
            cookieProvider: { [] })
    }

    func testHistoryReadsTheServersActivityNewestFirst() async throws {
        let recorder = RequestRecorder()
        let client = makeClient(
            #"{"activity":[{"from":9000,"to":9500,"by":"b"},{"from":1000,"to":1200,"by":null}]}"#
        ) { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
            recorder.record(request)
        }

        let versions = try await client.pageHistory(documentID: documentID)

        XCTAssertEqual(
            versions,
            [PageVersion(from: 9000, to: 9500, authors: ["b"]), PageVersion(from: 1000, to: 1200, authors: [])])
        XCTAssertEqual(
            recorder.urls,
            [
                "https://docs.example.org/collaboration/activity/v1/team/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
                    + "?group=true&groupMaxGap=1000&groupMaxDuration=1000&groupExclude=system"
            ])
    }

    func testAVersionIsReadAtItsEnd() async throws {
        let recorder = RequestRecorder()
        let client = makeClient(#"{"ydoc":"AQID"}"#) { recorder.record($0) }

        let state = try await client.pageState(
            documentID: documentID, at: PageVersion(from: 1000, to: 1200, authors: []))

        XCTAssertEqual(state, Data([1, 2, 3]))
        XCTAssertEqual(
            recorder.urls,
            [
                "https://docs.example.org/collaboration/changeset/v1/team/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
                    + "?to=1200&ydoc=true"
            ])
    }

    /// An empty page shown for a version the server did not send could be restored over real text.
    func testAVersionWithNoContentIsAnErrorNotAnEmptyPage() async {
        for body in [#"{"ydoc":null}"#, #"{"ydoc":""}"#, #"{"ydoc":"not base64!"}"#] {
            let client = makeClient(body)
            do {
                _ = try await client.pageState(
                    documentID: documentID, at: PageVersion(from: 1000, to: 1200, authors: []))
                XCTFail(body)
            } catch {}
        }
    }

    /// The restore marks its own change; the undo asks for that mark alone, so nobody's text goes with it.
    func testARestoreIsMarkedAndItsUndoNamesOnlyThatMark() async throws {
        let recorder = RequestRecorder()
        let client = makeClient("{}") { request in
            XCTAssertEqual(request.value(forHTTPHeaderField: "Origin"), "https://docs.example.org")
            recorder.record(request)
            let sent = bodyData(from: request)
                .flatMap { try? JSONSerialization.jsonObject(with: $0) as? NSDictionary }
            // The restore's own change carries the mark; the undo looks for it.
            let key = recorder.methods.count == 1 ? "customAttributions" : "withCustomAttributions"
            XCTAssertEqual(
                sent,
                ["from": 1201, key: [["k": "schrift-restore", "v": "bbbbbbbb-bbbb-cccc-dddd-eeeeeeeeeeee"]]]
                    as NSDictionary)
        }
        let version = PageVersion(from: 1000, to: 1200, authors: [])
        let restoreID = try XCTUnwrap(UUID(uuidString: "BBBBBBBB-BBBB-CCCC-DDDD-EEEEEEEEEEEE"))

        try await client.restorePage(documentID: documentID, to: version, restoreID: restoreID)
        try await client.undoRestore(documentID: documentID, to: version, restoreID: restoreID)

        XCTAssertEqual(recorder.methods, ["POST", "POST"])
        XCTAssertEqual(
            Set(recorder.urls),
            ["https://docs.example.org/collaboration/rollback/v1/team/aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"])
    }

    func testCloseEditsByTwoPeopleAreOneVersion() {
        let versions = pageVersions(
            from: [
                .init(from: 5000, to: 5100, by: "a"), .init(from: 300, to: 400, by: "b"),
                .init(from: 0, to: 200, by: "a"), .init(from: 900, to: 1100, by: "b"),
            ], granularity: 1000)

        XCTAssertEqual(
            versions,
            [
                PageVersion(from: 5000, to: 5100, authors: ["a"]),
                // Close to the one before, but the two together would span more than one version.
                PageVersion(from: 900, to: 1100, authors: ["b"]),
                PageVersion(from: 0, to: 400, authors: ["a", "b"]),
            ])
    }

    /// Docs replayed older saves about a minute apart when it moved to Docs 6.
    func testVersionsTheServerImportedStayApart() {
        let versions = pageVersions(
            from: [
                .init(from: 0, to: 0, by: "system"), .init(from: 900, to: 900, by: "system"),
                .init(from: 1000, to: 1100, by: "a"),
            ], granularity: 1000)

        XCTAssertEqual(versions.map(\.to), [1100, 900, 0])
        XCTAssertEqual(versions.map(\.people), [["a"], [], []])
    }

    func testTheGranularityFallsBackWhenTheServerNamesNone() {
        XCTAssertEqual(ServerConfig().versionGranularity, 60_000)
        XCTAssertEqual(ServerConfig(collaborationVersionGranularityMs: 0).versionGranularity, 60_000)
        XCTAssertEqual(ServerConfig(collaborationVersionGranularityMs: 5).versionGranularity, 5)
    }
}
