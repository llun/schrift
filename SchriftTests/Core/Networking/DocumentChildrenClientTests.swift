import XCTest

@testable import Schrift
@testable import SchriftCore

final class DocumentChildrenClientTests: XCTestCase {
    private let baseURL = URL(string: "https://docs.example.org/api/v1.0/")!
    // Alphabetic hex on purpose: the backend requires the lowercase form.
    private let parentID = UUID(uuidString: "AAAAAAAA-BBBB-4CCC-8DDD-EEEEFFFF0000")!
    private let parentPath = "documents/aaaaaaaa-bbbb-4ccc-8ddd-eeeeffff0000/children/"
    private let treePath = "documents/aaaaaaaa-bbbb-4ccc-8ddd-eeeeffff0000/tree/"

    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    private func makeClient() -> DocsAPIClient {
        DocsAPIClient(baseURL: baseURL, session: MockURLProtocol.makeSession(), cookieProvider: { [] })
    }

    private static func documentJSON(id: String, title: String) -> String {
        """
        {
            "id": "\(id)",
            "title": "\(title)",
            "excerpt": null,
            "abilities": {},
            "computed_link_reach": "restricted",
            "computed_link_role": null,
            "created_at": "2026-01-15T10:30:00Z",
            "creator": null,
            "depth": 2,
            "link_role": "reader",
            "link_reach": "restricted",
            "numchild": 0,
            "path": "00010001",
            "updated_at": "2026-01-15T10:30:00Z",
            "user_role": "owner"
        }
        """
    }

    func testListChildrenGetsTheLowercasedChildrenPathAndDecodesThePage() async throws {
        let body = """
            {"count": 2, "next": null, "previous": null, "results": [
                \(Self.documentJSON(id: "11111111-1111-4111-8111-111111111111", title: "First")),
                \(Self.documentJSON(id: "22222222-2222-4222-8222-222222222222", title: "Second"))
            ]}
            """.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let children = try await makeClient().listChildren(documentID: parentID)

        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(
            MockURLProtocol.lastRequest?.url?.absoluteString,
            baseURL.absoluteString + parentPath + "?page_size=200")
        XCTAssertEqual(children.map(\.title), ["First", "Second"])
        // A create response omits `is_favorite`; the list fixture does too and must still decode.
        XCTAssertEqual(children.map(\.isFavorite), [false, false])
    }

    func testListChildrenOfAChildlessDocumentDecodesAnEmptyPage() async throws {
        let body = #"{"count": 0, "next": null, "previous": null, "results": []}"#.data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let children = try await makeClient().listChildren(documentID: parentID)

        XCTAssertTrue(children.isEmpty)
    }

    func testListChildrenWalksEveryPageUntilNextIsNilWithoutFollowingNextURL() async throws {
        let log = RequestRecorder()
        let pages: [Int: Data] = [
            1: documentPageFixture(Array(1...20), count: 45, hasNext: true),
            2: documentPageFixture(Array(21...40), count: 45, hasNext: true),
            3: documentPageFixture(Array(41...45), count: 45, hasNext: false),
        ]
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            let page = requestedPage(request) ?? 1
            return .init(statusCode: 200, headers: [:], body: pages[page] ?? Data(), error: nil)
        }

        let children = try await makeClient().listChildren(documentID: parentID)

        XCTAssertEqual(children.map(\.title), pagedTitles(1...45))
        XCTAssertEqual(
            log.urls,
            [
                baseURL.absoluteString + parentPath + "?page_size=200",
                baseURL.absoluteString + parentPath + "?page=2&page_size=200",
                baseURL.absoluteString + parentPath + "?page=3&page_size=200",
            ])
        XCTAssertEqual(log.count(ofMethod: "GET", urlContaining: "elsewhere.example"), 0)
    }

    func testListChildrenDropsRepeatedIDsAcrossPages() async throws {
        let pages: [Int: Data] = [
            1: documentPageFixture([1, 2, 3], count: 4, hasNext: true),
            2: documentPageFixture([2, 3, 4], count: 4, hasNext: false),
        ]
        MockURLProtocol.stubHandler = { request in
            let page = requestedPage(request) ?? 1
            return .init(statusCode: 200, headers: [:], body: pages[page] ?? Data(), error: nil)
        }

        let children = try await makeClient().listChildren(documentID: parentID)

        XCTAssertEqual(children.map(\.id), [1, 2, 3, 4].map(pagedID))
    }

    func testListChildrenThrowsWhenALaterPageFails() async {
        let page1 = documentPageFixture(Array(1...20), count: 45, hasNext: true)
        MockURLProtocol.stubHandler = { request in
            if requestedPage(request) == nil {
                return .init(statusCode: 200, headers: [:], body: page1, error: nil)
            }
            return .init(statusCode: 503, headers: [:], body: Data(), error: nil)
        }

        do {
            _ = try await makeClient().listChildren(documentID: parentID)
            XCTFail("Expected page 2 failure to throw")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .server(statusCode: 503))
        } catch {
            XCTFail("Unexpected error \(error)")
        }
    }

    func testListChildrenCapsAnEndlessNextLink() async throws {
        let log = RequestRecorder()
        let repeating = documentPageFixture([1], count: 9999, hasNext: true)
        let last = documentPageFixture([1], count: 9999, hasNext: false)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            // Ends eventually, so losing the cap fails the test instead of hanging it.
            let isPastTheCap = log.count(ofMethod: "GET") > 2 * DocsAPIClient.maxFullListPages
            return .init(statusCode: 200, headers: [:], body: isPastTheCap ? last : repeating, error: nil)
        }

        let children = try await makeClient().listChildren(documentID: parentID)

        XCTAssertEqual(log.count(ofMethod: "GET"), DocsAPIClient.maxFullListPages)
        XCTAssertEqual(children.map(\.id), [pagedID(1)])
    }

    func testListChildrenStopsOnAnEmptyPageEvenWhenNextIsPresent() async throws {
        let log = RequestRecorder()
        let emptyWithNext = documentPageFixture([], count: 0, hasNext: true)
        MockURLProtocol.stubHandler = { request in
            log.record(request)
            return .init(statusCode: 200, headers: [:], body: emptyWithNext, error: nil)
        }

        let children = try await makeClient().listChildren(documentID: parentID)

        XCTAssertEqual(log.count(ofMethod: "GET"), 1)
        XCTAssertTrue(children.isEmpty)
    }

    /// A tree node is a list row plus its level, so the fixture is the row with `children` folded in.
    private static func treeNode(id: String, title: String, children: [String] = []) -> String {
        let row = documentJSON(id: id, title: title).trimmingCharacters(in: .whitespacesAndNewlines)
        return String(row.dropLast()) + ",\"children\": [\(children.joined(separator: ","))]}"
    }

    func testDocumentTreeGetsTheLowercasedTreePathAndDecodesTheNodesBeneath() async throws {
        let body = Self.treeNode(
            id: "11111111-1111-4111-8111-111111111111", title: "Team handbook",
            children: [
                Self.treeNode(
                    id: "aaaaaaaa-bbbb-4ccc-8ddd-eeeeffff0000", title: "Onboarding",
                    children: [Self.treeNode(id: "33333333-3333-4333-8333-333333333333", title: "Day one")]),
                Self.treeNode(id: "22222222-2222-4222-8222-222222222222", title: "Release notes"),
            ]
        ).data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 200, headers: [:], body: body, error: nil) }

        let tree = try await makeClient().documentTree(documentID: parentID)

        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(MockURLProtocol.lastRequest?.url?.absoluteString, baseURL.absoluteString + treePath)
        XCTAssertEqual(tree.document.title, "Team handbook")
        XCTAssertEqual(tree.children.map(\.document.title), ["Onboarding", "Release notes"])
        XCTAssertEqual(
            tree.children.first?.children.map(\.document.title), ["Day one"],
            "the level beneath the page that was asked about")
        XCTAssertEqual(
            tree.children.last?.children.count, 0,
            "a sibling off the path carries an empty level, which is not the same as having none")
    }

    /// An older server has no such route at all; the drawer reads every failure as "no tree".
    func testDocumentTreeMapsAMissingRoute() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 404, headers: [:], body: Data(), error: nil) }

        do {
            _ = try await makeClient().documentTree(documentID: parentID)
            XCTFail("expected a thrown error")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .notFound)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }

    func testCreateChildPostsOnlyTheTitleAndDecodesTheNewDocument() async throws {
        let body = Self.documentJSON(id: "33333333-3333-4333-8333-333333333333", title: "Sub page")
            .data(using: .utf8)!
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 201, headers: [:], body: body, error: nil) }

        let child = try await makeClient().createChild(documentID: parentID, title: "Sub page")

        XCTAssertEqual(child.id, UUID(uuidString: "33333333-3333-4333-8333-333333333333"))
        XCTAssertEqual(child.title, "Sub page")
        XCTAssertEqual(MockURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(MockURLProtocol.lastRequest?.url?.absoluteString, baseURL.absoluteString + parentPath)
        let sentBody = MockURLProtocol.lastRequest.flatMap(bodyData(from:))
        let json = try XCTUnwrap(sentBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: String] })
        XCTAssertEqual(json, ["title": "Sub page"])
    }

    func testCreateChildMapsAForbiddenResponse() async {
        MockURLProtocol.stubHandler = { _ in .init(statusCode: 403, headers: [:], body: Data(), error: nil) }

        do {
            _ = try await makeClient().createChild(documentID: parentID, title: "x")
            XCTFail("expected a thrown error")
        } catch let error as DocsAPIError {
            XCTAssertEqual(error, .forbidden)
        } catch {
            XCTFail("unexpected error \(error)")
        }
    }
}
